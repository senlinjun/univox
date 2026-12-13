//! TeamSpeak 3 protocol backend restored from commit `ab5be0e`.
//! Runs alongside the pure-Univox backend inside `api.rs`; selected when
//! `protocol == "ts3"` or when `"auto"` falls back from TCP probing.

use crate::{
    Command, TsChannel, TsChannelGroup, TsClient, TsEvent, TsFtEntry, TsPerm, TsServerGroup,
    AUDIO_STREAM, COMMAND_TX, ENTRY_SOUND_PLAYING, FRAME_SIZE, FT_TASKS, IDENTITY_STASH,
    PLAYED_SAMPLES, RUNTIME, SFX_ARMED, SFX_DEFERRED_TEARDOWN, SFX_SUPPRESS_DISCONNECT, STATE,
    SWIPE_DISCONNECT, TALKING_CLIENTS,
    mic_pipeline::MIC_PIPELINE, recording,
};
use crate::api::{
    apply_snapshot, contain_panic, decode_to_client_buffer, entry_sound_frames,
    maybe_publish_ft_progress, panic_msg, push_diag, push_perm_op, push_perm_op_like_ft,
    push_sfx, restart_output_stream, schedule_sfx_teardown, schedule_teardown_after_kick_sfx,
    spawn_maintenance_task, try_send_cmd, RecentClients,
    SFX_AWAY_ACTIVATED, SFX_AWAY_DEACTIVATED, SFX_CHANNELGROUP_CHANGED, SFX_CHANNEL_CREATED,
    SFX_CHANNEL_DELETED, SFX_CHANNEL_EDITED, SFX_CHANNEL_MOVED, SFX_CHANNEL_SWITCHED,
    SFX_CHAT_INBOUND, SFX_CHAT_OUTBOUND, SFX_CONNECTED, SFX_CONNECTION_LOST, SFX_DISCONNECTED,
    SFX_ENTRY_SOUND, SFX_MIC_ACTIVATED, SFX_MIC_MUTED, SFX_NEUTRAL_AWAY_FROM_CURRENT,
    SFX_NEUTRAL_BANNED_SERVER, SFX_NEUTRAL_CONN_CONNECTED, SFX_NEUTRAL_CONN_LOST,
    SFX_NEUTRAL_CONN_DISCONNECTED, SFX_NEUTRAL_KICKED_CH_AWAY, SFX_NEUTRAL_KICKED_CH_TO_CURRENT,
    SFX_NEUTRAL_KICKED_SERVER, SFX_NEUTRAL_MOVED_AWAY, SFX_NEUTRAL_MOVED_TO_CURRENT,
    SFX_NEUTRAL_RECORDING_ACTIVE, SFX_NEUTRAL_RECORDING_STARTED,
    SFX_NEUTRAL_RECORDING_STOPPED, SFX_NEUTRAL_TO_CURRENT, SFX_SOUND_MUTED, SFX_SOUND_RESUMED,
    SFX_YOU_KICKED_CHANNEL, SFX_YOU_KICKED_SERVER, SFX_YOU_WERE_BANNED, SFX_YOU_WERE_MOVED,
    SFX_YOU_WERE_POKED,
};

use futures::FutureExt;
use std::collections::HashMap;
use std::io::{Read as _, Write as _};
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;
use univox_core_ts3::connect::{ConnectOptions, InitialChannel};
use univox_core_ts3::event::Event as UxEvent;
use univox_core_ts3::event::EventStream;
use univox_core_ts3::id::{ChannelId, MemberId};
use univox_core_ts3::model::{
    ChannelOptions, ClientMoveReason, DisconnectReason, MemberLeftReason, MessageTarget,
    Permanence,
};
use univox_core_ts3::session::Session as _;
use univox_ts3::session::{self_clid, Ts3ConnectOptions, Ts3Session};
use univox_ts3::{FileDownload, FileUpload, SelfUpdate, Ts3Ext as _};
use univox_ts3_proto::{hash_password, Command as Ts3Command, PacketType, RowExt, VoiceData};

/// runtime — `FileDownload::next_chunk` is async — and polls the
/// cooperative cancel flag between chunks. Dropping the handle mid-transfer
/// closes the TCP stream, which aborts the transfer server-side.
fn spawn_download_task(task_id: u32, mut dl: FileDownload) {
    RUNTIME.spawn(async move {
        let (local_path, cancel_flag) = match FT_TASKS.get(&task_id) {
            Some(t) => (t.local_path.clone(), t.cancel.clone()),
            None => return, // task vanished while starting
        };
        let total = dl.size();
        if let Some(t) = FT_TASKS.get(&task_id) {
            t.total.store(total, Ordering::Relaxed);
        }
        if let Some(t) = FT_TASKS.get(&task_id) {
            maybe_publish_ft_progress(task_id, &t, true);
        }
        let result: Result<(), String> = async {
            if let Some(parent) = std::path::Path::new(&local_path).parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            let mut file = std::fs::File::create(&local_path).map_err(|e| format!("{e}"))?;
            let mut received: u64 = 0;
            loop {
                if cancel_flag.load(Ordering::Relaxed) {
                    // Keep the partial file; Dart reports the cancellation.
                    drop(file);
                    drop(dl);
                    crate::finish_ft_task(task_id, false, Some("canceled".into()));
                    return Ok(());
                }
                match dl.next_chunk().await {
                    Ok(Some(chunk)) => {
                        file.write_all(&chunk).map_err(|e| format!("{e}"))?;
                        received += chunk.len() as u64;
                        FT_TASKS.get(&task_id).map(|t| {
                            t.done.store(received, Ordering::Relaxed);
                            maybe_publish_ft_progress(task_id, &t, false)
                        });
                    }
                    Ok(None) => break, // EOF — server finished sending
                    Err(e) => return Err(format!("{}", e)),
                }
            }
            if total > 0 && received < total {
                // Server closed early — treat as an incomplete transfer.
                crate::finish_ft_task(
                    task_id,
                    false,
                    Some(format!("incomplete transfer ({received}/{total} bytes)")),
                );
                return Ok(());
            }
            // Graceful stop: tells the server the transfer is over and
            // collects its final status.
            dl.finish()
                .await
                .map_err(|e| format!("transfer status: {}", e))?;
            FT_TASKS.get(&task_id).map(|t| {
                t.done.store(received, Ordering::Relaxed);
            });
            crate::finish_ft_task(task_id, true, None);
            Ok(())
        }
        .await;
        if let Err(e) = result {
            crate::finish_ft_task(task_id, false, Some(e));
        }
    });
}

/// Streams a local file into an accepted upload slot. `FileUpload::finish`
/// verifies the byte count and commits the file server-side; `abort`
/// deletes the partial file.
fn spawn_upload_task(task_id: u32, mut up: FileUpload, src: String) {
    RUNTIME.spawn(async move {
        let cancel_flag = match FT_TASKS.get(&task_id) {
            Some(t) => t.cancel.clone(),
            None => return,
        };
        let result: Result<(), String> = async {
            let mut file = std::fs::File::open(&src).map_err(|e| format!("{e}"))?;
            let mut buf = vec![0u8; 64 * 1024];
            loop {
                if cancel_flag.load(Ordering::Relaxed) {
                    up.abort().await.ok();
                    crate::finish_ft_task(task_id, false, Some("canceled".into()));
                    return Ok(());
                }
                let n = file.read(&mut buf).map_err(|e| format!("{e}"))?;
                if n == 0 {
                    break;
                }
                up.write_chunk(&buf[..n])
                    .await
                    .map_err(|e| format!("{}", e))?;
                FT_TASKS.get(&task_id).map(|t| {
                    t.done.fetch_add(n as u64, Ordering::Relaxed);
                    maybe_publish_ft_progress(task_id, &t, false);
                });
            }
            // Commit: verifies the byte count and waits for the server's
            // final status (notifystatusfiletransfer is consumed inside).
            up.finish().await.map_err(|e| format!("{}", e))?;
            crate::finish_ft_task(task_id, true, None);
            Ok(())
        }
        .await;
        if let Err(e) = result {
            crate::finish_ft_task(task_id, false, Some(e));
        }
    });
}

// ─── Permission hints (best effort) ─────────────────────────────────

/// Best-effort permission-hint bits derived from OUR OWN directly-assigned
/// permission list. tsclientlib computed these hints inside its bookkeeping
/// layer; univox does not model them, so the same bits are approximated from
/// the permsids we hold: a listed, non-negated, non-zero permission lights
/// its bit. Channel-scoped grants are not considered — treat the result as
/// the low-threshold UI hint it always was.
const CLIENT_HINT_TABLE: &[(u64, &str)] = &[
    (1, "i_client_kick_from_server_power"), // KICK_SERVER
    (2, "i_client_kick_from_channel_power"), // KICK_CHANNEL
    (4, "i_client_ban_power"),              // BAN
    (8, "i_client_move_power"),             // MOVE_CLIENT
    (16, "b_client_private_textmessage_send"), // PRIVATE_MESSAGE
    (32, "i_client_poke_power"),            // POKE
    (64, "i_client_whisper_power"),         // WHISPER
    (128, "i_client_complain_power"),       // COMPLAIN
    (256, "i_client_permission_modify_power"), // MODIFY_PERMISSIONS
];

const CHANNEL_HINT_TABLE: &[(u64, &str)] = &[
    (1, "i_channel_join_power"),            // JOIN
    (2, "i_channel_modify_power"),          // MODIFY
    (4, "b_channel_delete_flag_force"),     // FORCE_DELETE
    (8, "b_channel_delete_permanent"),      // DELETE (any permanence kind)
    (8, "b_channel_delete_semi_permanent"),
    (8, "b_channel_delete_temporary"),
    (16, "i_channel_subscribe_power"),      // SUBSCRIBE
    (64, "i_ft_file_upload_power"),         // FILE_UPLOAD
    (128, "i_ft_file_download_power"),      // FILE_DOWNLOAD
    (256, "i_ft_file_delete_power"),        // FILE_DELETE
    (512, "i_ft_file_rename_power"),        // FILE_RENAME
    (1024, "i_ft_file_browse_power"),       // FILE_BROWSE
    (2048, "i_ft_directory_create_power"),  // FILE_DIRECTORY_CREATE
    (2048, "i_ft_file_upload_power"),       // (upload power covers dirs)
    (4096, "i_channel_permission_modify_power"), // MODIFY_PERMISSIONS
];

fn hints_from_perms(own_perms: &[TsPerm], table: &[(u64, &str)]) -> u64 {
    let mut bits = 0u64;
    for (bit, permsid) in table {
        let granted = own_perms.iter().any(|p| {
            &p.name == permsid && !p.negated && p.value != 0
        });
        if granted {
            bits |= bit;
        }
    }
    bits
}

fn has_complete_self(clients: &[TsClient], own_client_id: u32) -> bool {
    own_client_id != 0
        && clients
            .iter()
            .any(|c| c.id == own_client_id && c.channel_id != 0 && !c.nickname.is_empty())
}

/// Rebuilds the roster JSON (channels + clients) from the univox book mirror.
/// Field-for-field compatible with the previous tsclientlib-backed version:
/// ts_ffi.dart parses these structs with hand-written fromJson code, so the
/// JSON keys are API. TS3-specific values (uid, database id, avatar hash,
/// groups, talk power, limits) arrive inside `extra` as their raw wire keys.
fn refresh_from_book(book: &univox_core_ts3::Book) -> (Vec<TsChannel>, Vec<TsClient>) {
    // One consistent read of the mirror: server + channels + members with
    // their runtime states + self_member.
    let Some((server, channels_raw, members_raw, self_member)) = book.with(|b| {
        (
            b.server.clone().unwrap_or_default(),
            b.channels.values().cloned().collect::<Vec<_>>(),
            b.members
                .values()
                .map(|m| {
                    (
                        m.clone(),
                        b.member_states.get(&m.id).cloned().unwrap_or_default(),
                    )
                })
                .collect::<Vec<_>>(),
            b.self_member.clone(),
        )
    }) else {
        return (Vec::new(), Vec::new());
    };

    // One STATE pass: write the server property snapshot (for the
    // server-settings dialog prefill; a successful serveredit lands here on
    // the next book event batch) and clone out the caches the per-channel /
    // per-client mapping below needs. The roster reconciler runs this on a
    // fixed cadence, so the old shape — one lock for the groups, one for
    // the perms, one per client — would contend with Dart's poll on big
    // rosters.
    let (
        state_own_id,
        state_nickname,
        self_input_muted,
        self_output_muted,
        self_away,
        cached_groups,
        own_perms,
        client_volumes,
        client_positions,
    ) = {
        let mut state = STATE.lock();
        // A cleared mirror (univox wipes the book around a temporary
        // disconnect) yields a default Server with an empty name — keep the
        // last known server snapshot until the re-prime refills it.
        if !server.name.is_empty() {
            state.server_name = server.name.clone();
            state.server_max_clients = if server.member_limit > 0 {
                Some(server.member_limit as u16)
            } else {
                None
            };
            // univox maps virtualserver_welcomemessage into
            // Server.host_message (with the host message as fallback); the
            // raw keys are preserved in extra — prefer them.
            state.server_welcome_message = server
                .extra
                .get("virtualserver_welcomemessage")
                .or_else(|| server.extra.get("virtualserver_hostmessage"))
                .cloned()
                .or_else(|| server.host_message.clone())
                .unwrap_or_default();
            state.server_has_password = server
                .extra
                .get("virtualserver_flag_password")
                .map(|v| v == "1");
        }
        (
            state.own_client_id,
            state.nickname.clone(),
            state.self_input_muted,
            state.self_output_muted,
            state.self_away,
            state.server_groups.clone(),
            state.own_perms.clone(),
            state.client_volumes.clone(),
            state.client_positions.clone(),
        )
    };
    let own_client_id = self_member
        .member_id
        .as_ref()
        .and_then(|m| m.as_u64())
        .filter(|&id| id != 0)
        .unwrap_or(state_own_id as u64) as u32;
    let default_cid = channels_raw
        .iter()
        .find(|c| c.is_default)
        .and_then(|c| c.id.as_u64())
        .filter(|&c| c != 0);
    let self_fallback_cid = self_member
        .channel_id
        .as_ref()
        .and_then(|c| c.as_u64())
        .filter(|&c| c != 0)
        .or(default_cid);
    let self_fallback_nick = if !self_member.nickname.is_empty() {
        self_member.nickname.clone()
    } else {
        state_nickname
    };

    // Per-channel client counts (with the same self-channel fallback so
    // channel badges stay in sync with the synthesized/completed self row).
    let mut count: HashMap<u64, u32> = HashMap::new();
    let mut saw_self = false;
    for (m, _) in &members_raw {
        let mid = m.id.as_u64().unwrap_or(0) as u32;
        let raw_cid = m.channel_id.as_ref().and_then(|c| c.as_u64()).filter(|&c| c != 0);
        let effective_cid = if own_client_id != 0 && mid == own_client_id {
            saw_self = true;
            raw_cid.or(self_fallback_cid)
        } else {
            raw_cid
        };
        if let Some(cid) = effective_cid {
            *count.entry(cid).or_insert(0) += 1;
        }
    }
    if own_client_id != 0 && !saw_self && !self_fallback_nick.is_empty() {
        if let Some(cid) = self_fallback_cid {
            *count.entry(cid).or_insert(0) += 1;
        }
    }

    let client_hints = hints_from_perms(&own_perms, &CLIENT_HINT_TABLE);
    let channel_hints = hints_from_perms(&own_perms, &CHANNEL_HINT_TABLE);

    let channels = channels_raw
        .iter()
        .map(|c| {
            let ex = |k: &str| c.extra.get(k).map(|s| s.as_str());
            let cid = c.id.as_u64().unwrap_or(0);
            TsChannel {
                id: cid as u32,
                name: c.name.clone(),
                parent_id: c.parent_id.as_ref().and_then(|p| p.as_u64()).unwrap_or(0) as u32,
                topic: c.topic.clone().unwrap_or_default(),
                has_password: c.password_protected,
                client_count: *count.get(&cid).unwrap_or(&0),
                order: c.order as u32,
                is_default: c.is_default,
                permission_hints: channel_hints,
                needed_talk_power: ex("channel_needed_talk_power")
                    .and_then(|v| v.parse::<i64>().ok())
                    .unwrap_or(0) as i32,
                // -1 = unlimited / inherited / not yet reported.
                max_clients: if ex("channel_flag_maxclients_unlimited") == Some("1") {
                    -1
                } else if c.user_limit > 0 {
                    c.user_limit as i32
                } else {
                    -1
                },
                is_permanent: c.permanence == Permanence::Permanent,
                is_semi_permanent: c.permanence == Permanence::SemiPermanent,
                description: c.description.clone().unwrap_or_default(),
                // -1 inherited, 0 unlimited, >0 limit.
                max_family_clients: if ex("channel_flag_maxfamilyclients_unlimited") == Some("1") {
                    0
                } else if ex("channel_flag_inherited_maxfamilyclients") == Some("1") {
                    -1
                } else {
                    ex("channel_maxfamilyclients")
                        .and_then(|v| v.parse::<i64>().ok())
                        .map(|v| v as i32)
                        .filter(|v| *v > 0)
                        .unwrap_or(-1)
                },
                delete_delay: ex("channel_delete_delay")
                    .and_then(|v| v.parse::<i64>().ok())
                    .unwrap_or(0),
            }
        })
        .collect();
    let mut clients: Vec<_> = members_raw
        .iter()
        .map(|(m, st)| {
            let ex = |k: &str| m.extra.get(k).map(|s| s.as_str());
            let id = m.id.as_u64().unwrap_or(0);
            let is_own = own_client_id != 0 && id as u32 == own_client_id;
            let nickname = if is_own && m.nickname.is_empty() {
                self_fallback_nick.clone()
            } else {
                m.nickname.clone()
            };
            let channel_id = m
                .channel_id
                .as_ref()
                .and_then(|c| c.as_u64())
                .filter(|&c| c != 0)
                .or_else(|| if is_own { self_fallback_cid } else { None })
                .unwrap_or(0) as u32;
            let uid = ex("client_unique_identifier").filter(|s| !s.is_empty()).map(String::from);
            let cid = id as u16;
            // What WE may do to this client (raw client-permission-hint bits).
            let permission_hints = client_hints;
            let server_groups: Vec<u64> = ex("client_servergroups")
                .unwrap_or("")
                .split(',')
                .filter(|s| !s.is_empty())
                .filter_map(|s| s.parse::<u64>().ok())
                .collect();
            let server_group_names: Vec<String> = server_groups
                .iter()
                .filter_map(|g| cached_groups.iter().find(|sg| sg.id == *g).map(|sg| sg.name.clone()))
                .collect();
            // 0 = normal client, 1 = server query (the query-admin variant
            // tsclientlib derived is not carried by univox's mirror).
            let client_type = match ex("client_type") {
                Some("1") => 1u8,
                _ => 0u8,
            };
            // Volume + 2D position — from the caches cloned in the single
            // STATE pass above (both keyed by UID).
            let (volume, pos) = {
                // Primary source: persisted dB value keyed by the user UID
                let persisted = uid
                    .as_ref()
                    .and_then(|uid| client_volumes.get(uid.as_str()).copied());
                let volume = persisted.unwrap_or_else(|| {
                    // Fallback: convert linear gain from jitter buffer → dB
                    crate::CLIENT_BUFFERS
                        .get(&cid)
                        .map(|b| {
                            let gain = f32::from_bits(b.volume.load(Ordering::Relaxed));
                            20.0 * gain.max(1e-10).log10()
                        })
                        .unwrap_or(0.0) // default: 0 dB = unity gain
                });
                let pos = uid
                    .as_ref()
                    .and_then(|uid| client_positions.get(uid.as_str()).copied());
                (volume, pos)
            };
            TsClient {
                id: id as u32,
                nickname,
                channel_id,
                uid,
                // Empty hash = the server announces no avatar for this client.
                avatar_hash: ex("client_flag_avatar")
                    .filter(|s| !s.is_empty())
                    .map(String::from),
                database_id: ex("client_database_id")
                    .and_then(|v| v.parse::<u64>().ok())
                    .unwrap_or(0),
                away: st.away_message.is_some(),
                input_muted: st.input_muted,
                output_muted: st.output_muted,
                client_type,
                is_channel_commander: st.channel_commander,
                is_recording: st.recording,
                is_priority_speaker: st.priority_speaker,
                // client_is_talker: missing on incremental rows — assume
                // granted rather than flashing a "cannot talk" state.
                talk_power_granted: ex("client_is_talker").map(|v| v == "1").unwrap_or(true),
                talk_power: st.talk_power as i32,
                permission_hints,
                server_groups,
                server_group_names,
                channel_group: ex("client_channel_group_id")
                    .and_then(|v| v.parse::<u64>().ok())
                    .unwrap_or(0) as u32,
                is_talking: TALKING_CLIENTS
                    .get(&cid)
                    .map(|t| t.elapsed().as_millis() < 500)
                    .unwrap_or(false),
                volume,
                pos_x: pos.map(|p| p.0),
                pos_y: pos.map(|p| p.1),
            }
        })
        .collect();
    if own_client_id != 0 && !clients.iter().any(|c| c.id == own_client_id) && !self_fallback_nick.is_empty() {
        if let Some(cid) = self_fallback_cid {
            let self_cid_u16 = own_client_id as u16;
            clients.push(TsClient {
                id: own_client_id,
                nickname: self_fallback_nick,
                channel_id: cid as u32,
                uid: None,
                avatar_hash: None,
                database_id: 0,
                away: self_away,
                input_muted: self_input_muted,
                output_muted: self_output_muted,
                client_type: 0,
                is_channel_commander: false,
                is_recording: false,
                is_priority_speaker: false,
                talk_power_granted: true,
                talk_power: 0,
                permission_hints: client_hints,
                server_groups: Vec::new(),
                server_group_names: Vec::new(),
                channel_group: 0,
                is_talking: TALKING_CLIENTS
                    .get(&self_cid_u16)
                    .map(|t| t.elapsed().as_millis() < 500)
                    .unwrap_or(false),
                volume: 0.0,
                pos_x: None,
                pos_y: None,
            });
        }
    }
    (channels, clients)
}


/// renders, so the raw rows are parsed here.
async fn refresh_group_lists(session: &Arc<Ts3Session>) {
    if let Ok(rows) = session.exec(Ts3Command::new("servergrouplist")).await {
        let groups: Vec<TsServerGroup> = rows
            .iter()
            .map(|r| TsServerGroup {
                id: r.get("sgid").and_then(|v| v.parse().ok()).unwrap_or(0),
                name: r.get("name").unwrap_or("").to_string(),
                is_permanent: r.get("savedb").map(|v| v == "1").unwrap_or(true),
                needed_member_add_power: r
                    .get("n_member_addp")
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(0),
                needed_member_remove_power: r
                    .get("n_member_removep")
                    .and_then(|v| v.parse().ok()),
                sort_id: r.get("sortid").and_then(|v| v.parse().ok()).unwrap_or(0),
            })
            .collect();
        STATE.lock().server_groups = groups;
    }
    if let Ok(rows) = session.exec(Ts3Command::new("channelgrouplist")).await {
        let groups: Vec<TsChannelGroup> = rows
            .iter()
            .map(|r| TsChannelGroup {
                id: r.get("cgid").and_then(|v| v.parse().ok()).unwrap_or(0),
                name: r.get("name").unwrap_or("").to_string(),
                is_permanent: r.get("savedb").map(|v| v == "1").unwrap_or(true),
                needed_member_add_power: r
                    .get("n_member_addp")
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(0),
                needed_member_remove_power: r
                    .get("n_member_removep")
                    .and_then(|v| v.parse().ok()),
                sort_id: r.get("sortid").and_then(|v| v.parse().ok()).unwrap_or(0),
            })
            .collect();
        STATE.lock().channel_groups = groups;
    }
}

/// Re-requests OUR OWN directly-assigned permission list (`clientpermlist`)
/// and stores it in STATE — the low-threshold UI hint. Resolves our own
/// database id first (the client protocol has no `whoami`).
async fn refresh_own_perms(session: &Arc<Ts3Session>) {
    let Ok(uid) = session.own_uid().await else {
        return;
    };
    let Ok(Some(dbid)) = session.dbid_from_uid(&uid).await else {
        return;
    };
    let Ok(rows) = session
        .exec(
            Ts3Command::new("clientpermlist")
                .param("cldbid", dbid.as_u64().unwrap_or(0))
                .opt("permsid"),
        )
        .await
    else {
        return;
    };
    let list: Vec<TsPerm> = rows
        .iter()
        .map(|r| TsPerm {
            name: r.get("permsid").unwrap_or("").to_string(),
            value: r.get("permvalue").and_then(|v| v.parse().ok()).unwrap_or(0),
            negated: r.get("permnegated").map(|v| v == "1").unwrap_or(false),
            skip: r.get("permskip").map(|v| v == "1").unwrap_or(false),
        })
        .collect();
    push_diag(&format!("own clientpermlist: {} entries", list.len()));
    STATE.lock().own_perms = list;
}

pub(crate) async fn do_connect(
    address: String,
    nickname: String,
    channel: Option<String>,
    password: Option<String>,
    token: Option<String>,
) -> Result<(), String> {
    crate::install_panic_hook();

    // Address prelude (same as the univox driver): parse invite links and
    // host[:port], resolve the port via TSDNS for bare hosts.
    let parsed = univox_ts3::address::parse(&address)
        .map_err(|e| format!("bad address {address}: {e}"))?;
    let port = if parsed.port_explicit {
        parsed.port
    } else {
        univox_ts3::address::resolve_port(
            &parsed.host,
            parsed.channel.as_deref().unwrap_or(""),
            univox_ts3::address::DEFAULT_TSDNS_PORT,
        )
        .await
        .map_err(|e| format!("port resolve failed: {e}"))?
    };

    // The Dart side persists the identity in the tsclientlib/tsproto JSON
    // shape ({key, counter, max_counter}); univox parses and re-serializes
    // that exact format, so the stored string round-trips unchanged.
    // An earlier Univox-only build could persist a plain `uvx_...` UID into
    // `client_identity`, so non-JSON / invalid stored strings fall back to a
    // fresh TS3 identity rather than failing the connect attempt.
    let identity_json = IDENTITY_STASH.lock().clone();
    let identity = parse_or_create_ts3_identity(identity_json.as_deref());

    let mut opts = ConnectOptions::new(format!("{}:{}", parsed.host, port))
        .nickname(nickname.clone());
    if let Some(ch) = channel.as_deref().filter(|c| !c.is_empty()) {
        opts = opts.initial_channel(InitialChannel::Path(ch.to_string()));
    }
    opts = opts.with_extension(Ts3ConnectOptions {
        server_password: password.clone().filter(|p| !p.is_empty()),
        privilege_key: token.clone().filter(|t| !t.is_empty()),
        upgrade_identity_to: Some(24),
        ..Default::default()
    });

    // Disarm channel-event SFX until the connect-time roster burst has flown
    // by; also reset the disconnect suppression and deferred-teardown flags
    // from a previous connection.
    SFX_ARMED.store(false, Ordering::Relaxed);
    SFX_SUPPRESS_DISCONNECT.store(false, Ordering::Relaxed);
    SFX_DEFERRED_TEARDOWN.store(false, Ordering::Relaxed);

    let session = Ts3Session::connect(opts, identity)
        .await
        .map_err(|e| format!("{e}"))?;

    // Subscribe to the event bus BEFORE the initial snapshot: the enterview
    // wave and any late channellist push emit bus events, and everything
    // emitted before the event loop's subscription used to be dropped by
    // the broadcast bus with no replay.
    let events = session.events();

    let own_id = self_clid(&session) as u32;

    // Subscribe to every channel so roster updates stream in, then fill the
    // group caches and our own permission list (both are plain execs whose
    // answers are parsed and stored directly — no event-driven collection).
    if let Err(e) = session.subscribe_all().await {
        // Permission-restricted servers deny bulk subscribe — the roster
        // then only grows with own-channel occupants. Make it visible.
        eprintln!("subscribe_all failed: {e}");
        push_diag(&format!("subscribe_all failed: {}", error_text(&e)));
    }
    refresh_group_lists(&session).await;
    refresh_own_perms(&session).await;

    let book = session.book();
    let (channels, clients) = refresh_from_book(&book);

    eprintln!(
        "do_connect: OK, {} channels, {} clients, own_id={}",
        channels.len(),
        clients.len(),
        own_id
    );
    // Ground truth for roster issues: where the mirror thinks we are.
    eprintln!(
        "do_connect: own roster entry: {:?}",
        clients
            .iter()
            .find(|c| c.id as u64 == own_id as u64)
            .map(|c| (c.nickname.clone(), c.channel_id))
    );

    // Server texts from initserver. The raw virtualserver_* keys are
    // preserved in Server.extra (see the univox bookkeeping pump).
    let server = book.server().unwrap_or_default();
    let ex = |k: &str| server.extra.get(k).cloned().unwrap_or_default();
    let welcome_message = ex("virtualserver_welcomemessage");
    let hostmessage = ex("virtualserver_hostmessage");
    let hostmessage_mode = ex("virtualserver_hostmessage_mode")
        .parse::<u8>()
        .unwrap_or(0);
    let ask_for_privilegekey = ex("virtualserver_ask_for_privilegekey") == "1";

    let (cmd_tx, cmd_rx) = tokio::sync::mpsc::unbounded_channel();
    let generation = crate::CONNECTION_GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    *COMMAND_TX.lock() = Some(cmd_tx);

    {
        // Under the roster gate: a late refresh_roster of the previous
        // connection computes its vectors outside the STATE lock, so it
        // could otherwise interleave between the generation bump above and
        // this assignment and resurrect the old roster.
        let _roster_gate = crate::ROSTER_SYNC.lock();
        let mut state = STATE.lock();
        state.connecting = false;
        state.connected = true;
        state.server_name = server.name.clone();
        state.own_client_id = own_id;
        // A fresh connection starts unmuted and present (no initial_state is
        // requested) — stale values from a previous session must not leak.
        state.self_input_muted = false;
        state.self_output_muted = false;
        state.self_away = false;
        state.channels = channels;
        state.clients = clients;
        state.pending_events.push_back(TsEvent::Connected {
            server_name: server.name.clone(),
            client_id: own_id,
            ask_for_privilegekey,
            welcome_message,
            hostmessage,
            hostmessage_mode,
            protocol: "ts3".to_string(),
        });
    }

    // Persist the identity actually used: the hash-cash upgrade ran before
    // the handshake and its counter/max_counter must reach Dart's storage,
    // or the next session resumes from a stale counter.
    *IDENTITY_STASH.lock() = Some(session.identity().to_tsclientlib_json());

    *crate::CONNECTION_STASH.lock() = Some(crate::ActiveSession::Ts3(session.clone()));

    // --- Push-mode audio output (cpal) with sample-driven mixing ---
    spawn_maintenance_task();
    restart_output_stream();
    // Queue the connected sound after the stream restart — the restart
    // drains the SFX queue, so pushing before it would lose the request.
    push_sfx(SFX_CONNECTED, "connected");

    // Arm channel-event SFX after the connect-time burst (the subscribe-all
    // enterview wave) has flown by; everything before that must stay silent.
    // Roster catch-up is the reconciler's job (see spawn_roster_reconciler)
    // — this used to be a one-shot 2 s refresh, too early for a late push
    // and forever too late to recover from an empty snapshot.
    let settle_generation = generation;
    RUNTIME.spawn(async move {
        tokio::time::sleep(Duration::from_secs(2)).await;
        let current_gen = crate::CONNECTION_GENERATION.load(Ordering::SeqCst);
        if current_gen == settle_generation && STATE.lock().connected {
            SFX_ARMED.store(true, Ordering::Relaxed);
            push_diag("sfx armed after connect settle");
        }
    });

    // Watch the roster settle: fast reconciliation while the connect burst
    // lands, then a slow drift-repair tick (see spawn_roster_reconciler).
    spawn_roster_reconciler(session.clone(), generation);

    let loop_session = session.clone();
    RUNTIME.spawn(async move {
        let handle = RUNTIME.spawn(event_loop(loop_session, events, cmd_rx, generation));
        let result = handle.catch_unwind().await;
        match result {
            Ok(_) => push_diag("event_loop: exited normally"),
            Err(e) => {
                let msg = panic_msg(&e);
                eprintln!("event_loop PANICKED: {} (gen={})", msg, generation);
                push_diag(&format!("event_loop PANICKED: {}", msg));
                // The loop died without running any of its teardown paths.
                // Leave a clean "disconnected" state behind — otherwise the
                // UI stays stuck on a ghost connection (no audio, disconnect
                // dead, reconnect blocked by connected=true).
                let current_gen = crate::CONNECTION_GENERATION.load(Ordering::SeqCst);
                if current_gen == generation {
                    let mut s = STATE.lock();
                    s.connected = false;
                    s.disconnect_requested = false;
                    s.pending_events.push_back(TsEvent::Disconnected {
                        reason: format!("Internal error: {}", msg),
                    });
                    drop(s);
                    schedule_sfx_teardown(SFX_CONNECTION_LOST);
                    *COMMAND_TX.lock() = None;
                }
            }
        }
        // Only the current generation may clear the flag: a stale loop
        // exiting after a newer one started would otherwise make
        // ts_disconnect take the synchronous fallback path against the
        // NEW session (its stash entry was already replaced).
        if crate::CONNECTION_GENERATION.load(Ordering::SeqCst) == generation {
            crate::EVENT_LOOP_ALIVE.store(false, Ordering::SeqCst);
        }
    });
    Ok(())
}

// ─── Roster reconciliation ───────────────────────────────────────────

/// One roster reconciliation tick: refresh STATE from the book mirror —
/// deliberately event-free, because neither the login dumps nor voice
/// traffic produce roster events, so a connect burst that landed late would
/// otherwise leave the tree empty until the next move — and probe the
/// server for dumps the mirror is still missing. Returns false when this
/// connection's window is over.
async fn reconcile_tick(
    session: &Arc<Ts3Session>,
    generation: u64,
    probe_channels: &mut bool,
    probe_clients: &mut bool,
) -> bool {
    if crate::CONNECTION_GENERATION.load(Ordering::SeqCst) != generation || !STATE.lock().connected
    {
        return false;
    }
    let book = session.book();
    refresh_roster(&book, generation);

    // Completeness: every TS3 server has at least one top-level channel,
    // and our own client is part of the roster as soon as it is primed.
    let (have_channels, have_self) = {
        let state = STATE.lock();
        (
            state.channels.iter().any(|c| c.parent_id == 0),
            has_complete_self(&state.clients, state.own_client_id),
        )
    };
    if have_channels && have_self {
        *probe_channels = true;
        *probe_clients = true;
        return true;
    }
    // Probes go through the command queue (serial execs — a direct exec
    // here would race the event loop's own commands) and fire once per
    // window; the response rows reach the book through the pump and the
    // next tick publishes them.
    if !*probe_channels && !have_channels {
        *probe_channels = true;
        if try_send_cmd(Command::SyncRoster {
            probe_channels: true,
            probe_clients: false,
        }) {
            push_diag("roster: channels missing — probing channellist");
        }
    }
    if !*probe_clients && !have_self {
        *probe_clients = true;
        if try_send_cmd(Command::SyncRoster {
            probe_channels: false,
            probe_clients: true,
        }) {
            push_diag("roster: own client missing — probing clientlist");
        }
    }
    true
}

/// Event-independent roster reconciler: 500 ms ticks for the first 10 s
/// after every connect/reconnect (the login burst can land in the book
/// late), then one tick per 10 s as drift repair for lost events. Each
/// superseded window (new connect/reconnect bumps ROSTER_RECONCILE_SEQ)
/// retires itself on its next wake-up.
fn spawn_roster_reconciler(session: Arc<Ts3Session>, generation: u64) {
    let seq = crate::ROSTER_RECONCILE_SEQ.fetch_add(1, Ordering::SeqCst) + 1;
    RUNTIME.spawn(async move {
        let mut probe_channels = false;
        let mut probe_clients = false;
        // Fast phase: watch the connect/reconnect burst settle.
        for _ in 0..20 {
            tokio::time::sleep(Duration::from_millis(500)).await;
            if crate::ROSTER_RECONCILE_SEQ.load(Ordering::SeqCst) != seq
                || !reconcile_tick(&session, generation, &mut probe_channels, &mut probe_clients)
                    .await
            {
                return;
            }
        }
        // Slow phase: drift repair — a lost roster event never self-heals
        // on a quiet server. Cheap by construction: one mirror read, and
        // refresh_roster only pushes to Dart on a real change.
        loop {
            tokio::time::sleep(Duration::from_secs(10)).await;
            if crate::ROSTER_RECONCILE_SEQ.load(Ordering::SeqCst) != seq
                || !reconcile_tick(&session, generation, &mut probe_channels, &mut probe_clients)
                    .await
            {
                return;
            }
        }
    });
}


fn leave_kind(reason: &MemberLeftReason) -> Option<u8> {
    match reason {
        MemberLeftReason::Moved { .. } => Some(1),
        MemberLeftReason::ChannelKicked { .. } => Some(2),
        MemberLeftReason::Left | MemberLeftReason::Timeout | MemberLeftReason::Quit => Some(3),
        MemberLeftReason::ServerKicked { .. } => Some(4),
        MemberLeftReason::Banned { .. } => Some(5),
        MemberLeftReason::Unsubscribed
        | MemberLeftReason::ServerStop
        | MemberLeftReason::Other(_) => None,
    }
}

fn leave_sfx(reason: &MemberLeftReason) -> Option<u8> {
    match reason {
        MemberLeftReason::Timeout => Some(SFX_NEUTRAL_CONN_LOST),
        MemberLeftReason::Left | MemberLeftReason::Quit => Some(SFX_NEUTRAL_CONN_DISCONNECTED),
        MemberLeftReason::ChannelKicked { .. } => Some(SFX_NEUTRAL_KICKED_CH_AWAY),
        MemberLeftReason::ServerKicked { .. } => Some(SFX_NEUTRAL_KICKED_SERVER),
        MemberLeftReason::Banned { .. } => Some(SFX_NEUTRAL_BANNED_SERVER),
        MemberLeftReason::Moved { .. } => Some(SFX_NEUTRAL_MOVED_AWAY),
        _ => None,
    }
}

/// `client_enter_channel.reason` for an enterview row: 0 = connected to the
/// server, 2 = moved in by someone, 3 = kicked into the channel. The wire
/// `reasonid` rides in the member's extra map. `None` = not chat-worthy
/// (subscription resync and friends).
fn enter_view_reason(member: &univox_core_ts3::model::Member) -> Option<u8> {
    match member.extra.get("reasonid").map(|s| s.as_str()) {
        Some("0") => Some(0),
        Some("1") => Some(2), // Moved
        Some("4") => Some(3), // KickChannel
        _ => None,
    }
}

/// The invoker's nickname for the leave kinds that have one ('' otherwise),
/// resolved from the book — the kicker usually stays in view.
fn invoker_name(book: &univox_core_ts3::Book, reason: &MemberLeftReason) -> String {
    let by = match reason {
        MemberLeftReason::Moved { by }
        | MemberLeftReason::ChannelKicked { by, .. }
        | MemberLeftReason::ServerKicked { by, .. }
        | MemberLeftReason::Banned { by, .. } => by,
        _ => return String::new(),
    };
    book.member(by.as_ref().unwrap_or(&MemberId::from_u64(0)))
        .map(|m| m.nickname)
        .unwrap_or_default()
}

/// Invoker name for SelfMoved/leave notices by raw id; only the moved/kicked
/// kinds carry one.
fn invoker_name_by_id(
    book: &univox_core_ts3::Book,
    invoker_id: Option<u64>,
    kind: u8,
) -> String {
    match kind {
        1 | 2 | 4 | 5 => invoker_id
            .map(MemberId::from_u64)
            .and_then(|id| book.member(&id))
            .map(|m| m.nickname)
            .unwrap_or_default(),
        _ => String::new(),
    }
}

fn book_channel_name(book: &univox_core_ts3::Book, id: u64) -> String {
    book.channel(&ChannelId::from_u64(id))
        .map(|c| c.name)
        .unwrap_or_default()
}

/// True when a client other than `exclude` sits in `channel` and is
/// recording (official CLIENT_RECORDING_IN_CHANNEL hint).
fn channel_has_recorder(book: &univox_core_ts3::Book, channel: u64, exclude: u64) -> bool {
    book.with(|b| {
        b.members.values().any(|m| {
            m.id.as_u64() != Some(exclude)
                && m.channel_id.as_ref().and_then(|c| c.as_u64()) == Some(channel)
                && b.member_states.get(&m.id).map(|s| s.recording).unwrap_or(false)
        })
    })
    .unwrap_or(false)
}

fn disconnect_reason_text(reason: &DisconnectReason) -> String {
    match reason {
        DisconnectReason::Requested { message } => {
            message.clone().unwrap_or_else(|| "User disconnected".into())
        }
        DisconnectReason::Timeout => "Connection timeout".into(),
        DisconnectReason::ServerStop => "Server stopped".into(),
        DisconnectReason::Kicked { message, .. } => {
            message.clone().unwrap_or_else(|| "Kicked from server".into())
        }
        DisconnectReason::Banned { message, .. } => {
            message.clone().unwrap_or_else(|| "Banned from server".into())
        }
        DisconnectReason::ServerDeleted => "Server deleted".into(),
        DisconnectReason::Network(m) | DisconnectReason::Auth(m) | DisconnectReason::Other(m) => {
            m.clone()
        }
    }
}

/// TS3 wire error id of a unified platform error (None for local errors).
fn ts3_error_code(e: &univox_core_ts3::error::Error) -> Option<i32> {
    match e {
        univox_core_ts3::error::Error::Platform { code, .. } => Some(*code),
        _ => None,
    }
}

/// 0x030d — the clientmove rejection for a wrong channel password.
const TS3_ERR_CHANNEL_INVALID_PASSWORD: i32 = 0x030d;

/// Human-readable text for a failed session call (PermOp / SendFailed).
fn error_text(e: &univox_core_ts3::error::Error) -> String {
    match e {
        univox_core_ts3::error::Error::Permission { missing } => {
            format!("missing permission {missing}")
        }
        univox_core_ts3::error::Error::Platform { code, message, .. } => {
            format!("{message} (0x{code:04x})")
        }
        other => format!("{other}"),
    }
}


/// Channel flavor of [apply_snapshot]: a snapshot without root channels is
/// as useless as an empty one — every TS3 server has at least one top-level
/// channel, so a rootless dump means the mirror is incomplete, and clients
/// (rendered nested under channels in the UI) would all disappear.
pub(crate) fn apply_channel_snapshot(current: &mut Vec<TsChannel>, snapshot: Vec<TsChannel>) -> bool {
    if !snapshot.is_empty()
        && !snapshot.iter().any(|c| c.parent_id == 0)
        && current.iter().any(|c| c.parent_id == 0)
    {
        return false;
    }
    apply_snapshot(current, snapshot)
}

/// Rebuilds STATE's roster from the book mirror and tells Dart — only when
/// something actually changed (the reconciler runs this on a fixed cadence;
/// unconditional pushes would chatter Dart's poll). Gated on the connection
/// generation so a stale task can never write a newer connection's state.
fn refresh_roster(book: &univox_core_ts3::Book, generation: u64) {
    // Serialized with the connect-time assignment (see ROSTER_SYNC): the
    // generation check must be re-read under the same gate, otherwise a
    // task that computed its snapshot before the bump could still win the
    // race and install stale data after it.
    let _gate = crate::ROSTER_SYNC.lock();
    if crate::CONNECTION_GENERATION.load(Ordering::SeqCst) != generation {
        return;
    }
    let (ch, cl) = refresh_from_book(book);
    let mut state = STATE.lock();
    let ch_changed = apply_channel_snapshot(&mut state.channels, ch);
    let cl_changed = apply_snapshot(&mut state.clients, cl);
    if ch_changed || cl_changed {
        state.pending_events.push_back(TsEvent::ChannelsUpdated {});
    }
}

/// Voice packets from univox's raw sink: S2C (+ whisper, decoded like
/// normal voice) are decoded per speaker; C2S echoes are ignored.
fn on_voice_data(vd: VoiceData) {
    match vd {
        VoiceData::S2C { id, from, data, .. } | VoiceData::S2CWhisper { id, from, data, .. } => {
            contain_panic("voice decode", || {
                decode_to_client_buffer(from, id, data)
            });
        }
        _ => {}
    }
}

/// Central per-event handler: refreshes the roster from the book mirror,
/// pushes the Dart-facing events (chat / poke / notices) and classifies the
/// channel-event sounds. Returns true when the voice-sink subscription must
/// be renewed (the supervisor swapped the connection on a reconnect).
async fn handle_univox_event(
    ev: UxEvent,
    session: &Arc<Ts3Session>,
    recent: &mut RecentClients,
    generation: u64,
) -> bool {
    if !STATE.lock().connected {
        return false;
    }
    // An event queued by a previous connection can surface after the new
    // connection bumped the generation and claimed STATE — the old session's
    // book must never touch the new roster.
    if crate::CONNECTION_GENERATION.load(Ordering::SeqCst) != generation {
        return false;
    }
    let own_client = self_clid(session);
    let own_channel = {
        let state = STATE.lock();
        state
            .clients
            .iter()
            .find(|c| c.id as u64 == own_client)
            .map(|c| c.channel_id as u64)
    };
    let book = session.book();
    let armed = SFX_ARMED.load(Ordering::Relaxed);

    match ev {
        // A poke is a dedicated message target (notifyclientpoke) and must
        // NOT show up in the chat — it gets its own event (Dart shows a
        // system notification). Everything else is a text message routed by
        // target mode; our own echoes skip the inbound sound.
        UxEvent::MessageCreated { message } => {
            let author = message.author.as_ref().and_then(|a| a.as_u64()).unwrap_or(0);
            let name = message.author_name.clone();
            let inbound = armed && author != own_client;
            match message.target {
                Some(MessageTarget::Poke(_)) => {
                    STATE.lock().pending_events.push_back(TsEvent::Poke {
                        from_client: name.clone(),
                        from_client_id: author as u32,
                        message: message.content.clone(),
                    });
                    if armed {
                        push_sfx(SFX_YOU_WERE_POKED, &name);
                    }
                }
                Some(MessageTarget::Server) => {
                    STATE
                        .lock()
                        .pending_events
                        .push_back(TsEvent::TextMessage {
                            from_client: name.clone(),
                            from_client_id: author as u32,
                            to_client_id: 0,
                            target_mode: 3u8,
                            message: message.content.clone(),
                        });
                    if inbound {
                        push_sfx(SFX_CHAT_INBOUND, &name);
                    }
                }
                Some(MessageTarget::Direct(tid)) => {
                    STATE
                        .lock()
                        .pending_events
                        .push_back(TsEvent::TextMessage {
                            from_client: name.clone(),
                            from_client_id: author as u32,
                            // The echo of our own sent PM carries the OTHER
                            // party here — that is what lets Dart file the
                            // message under the right conversation.
                            to_client_id: tid.as_u64().unwrap_or(0) as u32,
                            target_mode: 1u8,
                            message: message.content.clone(),
                        });
                    if inbound {
                        push_sfx(SFX_CHAT_INBOUND, &name);
                    }
                }
                Some(MessageTarget::Channel(_)) => {
                    STATE
                        .lock()
                        .pending_events
                        .push_back(TsEvent::TextMessage {
                            from_client: name.clone(),
                            from_client_id: author as u32,
                            to_client_id: 0,
                            target_mode: 2u8,
                            message: message.content.clone(),
                        });
                    if inbound {
                        push_sfx(SFX_CHAT_INBOUND, &name);
                    }
                }
                _ => {}
            }
        }
        // Someone entered the view. Initial dumps are silent (they never
        // produce events); our own entry is covered by the connected event.
        UxEvent::MemberJoined { member } => {
            let mid = member.id.as_u64().unwrap_or(0);
            let entered_own =
                member.channel_id.as_ref().and_then(|c| c.as_u64()) == own_channel;
            let reason = enter_view_reason(&member);
            refresh_roster(&book, generation);
            if mid == own_client || !armed {
                return false;
            }
            if entered_own {
                if let Some(r) = reason {
                    if !recent.sfx_dedupe(mid) {
                        match r {
                            0 => push_sfx(SFX_NEUTRAL_CONN_CONNECTED, &member.nickname),
                            2 => push_sfx(SFX_NEUTRAL_MOVED_TO_CURRENT, &member.nickname),
                            3 => push_sfx(SFX_NEUTRAL_KICKED_CH_TO_CURRENT, &member.nickname),
                            _ => {}
                        }
                    }
                    if !recent.chat_dedupe(mid) {
                        STATE
                            .lock()
                            .pending_events
                            .push_back(TsEvent::ClientEnterChannel {
                                client_id: mid as u32,
                                nickname: member.nickname.clone(),
                                reason: r,
                            });
                    }
                }
            }
        }
        UxEvent::MemberLeft { id, reason } => {
            let mid = id.as_u64().unwrap_or(0);
            // The book already dropped the member; the previous roster holds
            // the nickname and their channel.
            let (nickname, was_channel) = {
                let state = STATE.lock();
                match state.clients.iter().find(|c| c.id as u64 == mid) {
                    Some(c) => (c.nickname.clone(), Some(c.channel_id as u64)),
                    None => (String::new(), None),
                }
            };
            if mid == own_client {
                // Our own removal: only kicks and bans produce a sound — the
                // server closes the connection right after, and the
                // "disconnected" sound must not stack on top.
                match &reason {
                    MemberLeftReason::ChannelKicked { .. } => {
                        // The same kick can also arrive as ClientMoved —
                        // the window dedupes the double report.
                        if !recent.sfx_dedupe(mid) {
                            push_sfx(SFX_YOU_KICKED_CHANNEL, &nickname);
                        }
                    }
                    MemberLeftReason::ServerKicked { .. } => {
                        SFX_SUPPRESS_DISCONNECT.store(true, Ordering::Relaxed);
                        push_sfx(SFX_YOU_KICKED_SERVER, &nickname);
                    }
                    MemberLeftReason::Banned { .. } => {
                        SFX_SUPPRESS_DISCONNECT.store(true, Ordering::Relaxed);
                        push_sfx(SFX_YOU_WERE_BANNED, &nickname);
                    }
                    _ => {}
                }
            } else if was_channel == own_channel && armed {
                if let Some(kind) = leave_kind(&reason) {
                    if !recent.chat_dedupe(mid) {
                        let invoker = invoker_name(&book, &reason);
                        STATE
                            .lock()
                            .pending_events
                            .push_back(TsEvent::ClientLeaveChannel {
                                client_id: mid as u32,
                                nickname: nickname.clone(),
                                kind,
                                invoker,
                            });
                    }
                }
                if let Some(sound) = leave_sfx(&reason) {
                    if !recent.sfx_dedupe(mid) {
                        push_sfx(sound, &nickname);
                    }
                }
            }
            refresh_roster(&book, generation);
        }
        // Incremental client updates (mute/away/recording/talk-power
        // echoes). The row carries only the changed fields.
        UxEvent::MemberUpdated { member } => {
            let mid = member.id.as_u64().unwrap_or(0);
            let in_own =
                member.channel_id.as_ref().and_then(|c| c.as_u64()) == own_channel;
            refresh_roster(&book, generation);
            if !armed {
                return false;
            }
            if mid == own_client {
                if let Some(v) = member.extra.get("client_input_muted") {
                    push_sfx(
                        if v == "1" { SFX_MIC_MUTED } else { SFX_MIC_ACTIVATED },
                        "input muted",
                    );
                }
                if let Some(v) = member.extra.get("client_output_muted") {
                    push_sfx(
                        if v == "1" { SFX_SOUND_MUTED } else { SFX_SOUND_RESUMED },
                        "output muted",
                    );
                }
                if member.extra.contains_key("client_away_message")
                    || member.extra.contains_key("client_away")
                {
                    let away = member
                        .extra
                        .get("client_away")
                        .map(|v| v == "1")
                        .unwrap_or_else(|| {
                            member
                                .extra
                                .get("client_away_message")
                                .map(|v| !v.is_empty())
                                .unwrap_or(false)
                        });
                    push_sfx(
                        if away { SFX_AWAY_ACTIVATED } else { SFX_AWAY_DEACTIVATED },
                        "away",
                    );
                }
                // Joining a channel auto-assigns its default channel group;
                // the server broadcasts that as an update right after our
                // own move — not a real group change, so require that no
                // recent movement of ours is in flight.
                if member.extra.contains_key("client_channel_group_id")
                    && !recent.sfx_is_recent(own_client)
                {
                    push_sfx(SFX_CHANNELGROUP_CHANGED, "channel group");
                }
            } else if in_own {
                if let Some(v) = member.extra.get("client_is_recording") {
                    // Incremental row: the key's presence implies a change.
                    if !recent.sfx_dedupe(mid) {
                        push_sfx(
                            if v == "1" {
                                SFX_NEUTRAL_RECORDING_STARTED
                            } else {
                                SFX_NEUTRAL_RECORDING_STOPPED
                            },
                            &member.nickname,
                        );
                    }
                }
            }
        }
        UxEvent::ClientMoved { member, channel, invoker, reason } => {
            let mid = member.as_u64().unwrap_or(0);
            let to_channel = channel.as_u64().unwrap_or(0);
            let invoker_id = invoker.as_ref().and_then(|i| i.as_u64());
            let kicked = matches!(reason, ClientMoveReason::ChannelKicked { .. });
            let third_party = matches!(invoker_id, Some(inv) if inv != mid && inv != 0);
            let (from_channel, nickname) = {
                let state = STATE.lock();
                match state.clients.iter().find(|c| c.id as u64 == mid) {
                    Some(c) => (Some(c.channel_id as u64), c.nickname.clone()),
                    None => (None, String::new()),
                }
            };
            refresh_roster(&book, generation);
            if mid == own_client {
                // Self move: voluntary, forced by an admin, or a channel
                // kick — live captures show reasonid 4 arriving on this very
                // notification (reasonmsg + invoker attached).
                let kind = if kicked {
                    2
                } else if third_party {
                    1
                } else {
                    0
                };
                let inv = invoker_name_by_id(&book, invoker_id, kind);
                STATE
                    .lock()
                    .pending_events
                    .push_back(TsEvent::SelfMoved {
                        to_channel_id: to_channel as u32,
                        to_channel_name: book_channel_name(&book, to_channel),
                        invoker: inv,
                        kind,
                    });
                if armed {
                    if kicked {
                        // A server may deliver the same kick as a leftview
                        // too — MemberLeft plays the sound there, the
                        // window dedupes the double report.
                        if !recent.sfx_dedupe(mid) {
                            push_sfx(SFX_YOU_KICKED_CHANNEL, "");
                        }
                    } else {
                        push_sfx(
                            if third_party { SFX_YOU_WERE_MOVED } else { SFX_CHANNEL_SWITCHED },
                            "",
                        );
                    }
                    // Official CLIENT_RECORDING_IN_CHANNEL: entering a
                    // channel that already has a recorder.
                    if channel_has_recorder(&book, to_channel, own_client) {
                        push_sfx(SFX_NEUTRAL_RECORDING_ACTIVE, "recorder in channel");
                    }
                }
            } else if armed {
                let was_own = from_channel == own_channel;
                let now_own = Some(to_channel) == own_channel;
                if was_own && !now_own {
                    // Left our channel: moved by an admin, on their own, or
                    // kicked out of it (a kick can also surface as leftview
                    // → MemberLeft; the dedupe windows swallow the double
                    // report).
                    let sound = if kicked {
                        SFX_NEUTRAL_KICKED_CH_AWAY
                    } else if third_party {
                        SFX_NEUTRAL_MOVED_AWAY
                    } else {
                        SFX_NEUTRAL_AWAY_FROM_CURRENT
                    };
                    if !recent.sfx_dedupe(mid) {
                        push_sfx(sound, &nickname);
                    }
                    let kind = if kicked {
                        2
                    } else if third_party {
                        1
                    } else {
                        0
                    };
                    if !recent.chat_dedupe(mid) {
                        let inv = invoker_name_by_id(&book, invoker_id, kind);
                        STATE
                            .lock()
                            .pending_events
                            .push_back(TsEvent::ClientLeaveChannel {
                                client_id: mid as u32,
                                nickname: nickname.clone(),
                                kind,
                                invoker: inv,
                            });
                    }
                } else if !was_own && now_own {
                    // 1 = joined on their own, 2 = moved in, 3 = kicked in.
                    let reason = if kicked {
                        3
                    } else if third_party {
                        2
                    } else {
                        1
                    };
                    if !recent.chat_dedupe(mid) {
                        STATE
                            .lock()
                            .pending_events
                            .push_back(TsEvent::ClientEnterChannel {
                                client_id: mid as u32,
                                nickname: nickname.clone(),
                                reason,
                            });
                    }
                    if !recent.sfx_dedupe(mid) {
                        push_sfx(
                            if kicked {
                                SFX_NEUTRAL_KICKED_CH_TO_CURRENT
                            } else if third_party {
                                SFX_NEUTRAL_MOVED_TO_CURRENT
                            } else {
                                SFX_NEUTRAL_TO_CURRENT
                            },
                            &nickname,
                        );
                    }
                }
            }
        }
        UxEvent::ChannelCreated { .. } => {
            // Only live creations land here — the initial channellist and
            // the subscribe-all replay never emit events.
            if armed {
                push_sfx(SFX_CHANNEL_CREATED, "");
            }
            refresh_roster(&book, generation);
        }
        UxEvent::ChannelUpdated { .. } => {
            if armed {
                push_sfx(SFX_CHANNEL_EDITED, "");
            }
            refresh_roster(&book, generation);
        }
        UxEvent::ChannelMoved { id, parent, .. } => {
            // Order-only moves are silent (previous behavior).
            let cid = id.as_u64().unwrap_or(0);
            let new_parent = parent.as_ref().and_then(|p| p.as_u64()).unwrap_or(0);
            let prev_parent = {
                let state = STATE.lock();
                state
                    .channels
                    .iter()
                    .find(|c| c.id as u64 == cid)
                    .map(|c| c.parent_id as u64)
            };
            if armed && prev_parent != Some(new_parent) {
                push_sfx(SFX_CHANNEL_MOVED, "");
            }
            refresh_roster(&book, generation);
        }
        UxEvent::ChannelDeleted { .. } => {
            if armed {
                push_sfx(SFX_CHANNEL_DELETED, "");
            }
            refresh_roster(&book, generation);
        }
        UxEvent::ServerUpdated { .. } => {
            refresh_roster(&book, generation);
        }
        // The session just (re)primed its book with the login dumps. The
        // dumps emit no roster events themselves — this is the deterministic
        // moment to pull the mirror, covering a channellist push that landed
        // after our connect-time snapshot and the post-reconnect re-prime.
        UxEvent::RosterSynced => {
            refresh_roster(&book, generation);
        }
        UxEvent::TemporarilyDisconnected { reason } => {
            // On reconnect the supervisor re-primes the whole roster as
            // fresh events; disarm so the resync stays silent.
            SFX_ARMED.store(false, Ordering::Relaxed);
            // The output stream stays up during a temporary disconnect (the
            // supervisor reconnects on its own), so the connection_lost
            // sound plays through it normally.
            push_sfx(SFX_CONNECTION_LOST, "temp disconnect");
            STATE.lock().pending_events.push_back(TsEvent::Error {
                message: format!("Temp disconnected: {}", disconnect_reason_text(&reason)),
            });
        }
        UxEvent::Reconnected => {
            // The supervisor re-primed the book already; refresh, track the
            // possibly-new client id and re-arm after the burst.
            let own = self_clid(session) as u32;
            STATE.lock().own_client_id = own;
            refresh_roster(&book, generation);
            // Restart the reconciliation window: the mirror was rebuilt and
            // the enterview burst re-flies — watch it settle again (also
            // retires any window the dropped connection left behind).
            spawn_roster_reconciler(session.clone(), generation);
            // The supervisor replays its last `update_self` record, but that
            // record is replaced wholesale on every call — SetMuted followed
            // by SetAway leaves only the away fields in it. Re-apply the full
            // triple from our own tracking (no-op when everything is off).
            let (input, output, away) = {
                let s = STATE.lock();
                (s.self_input_muted, s.self_output_muted, s.self_away)
            };
            if input || output || away {
                let session = session.clone();
                RUNTIME.spawn(async move {
                    let _ = session
                        .update_self(SelfUpdate {
                            input_muted: Some(input),
                            output_muted: Some(output),
                            away: Some(away),
                            away_message: if away { Some("Away".into()) } else { None },
                            ..Default::default()
                        })
                        .await;
                });
            }
            RUNTIME.spawn(async move {
                tokio::time::sleep(Duration::from_secs(2)).await;
                if STATE.lock().connected {
                    SFX_ARMED.store(true, Ordering::Relaxed);
                    push_diag("sfx armed after reconnect settle");
                }
            });
            return true; // renew the voice-sink subscription (new connection)
        }
        UxEvent::Closed { reason } => {
            let current_gen = crate::CONNECTION_GENERATION.load(Ordering::SeqCst);
            let user_initiated =
                matches!(reason, DisconnectReason::Requested { .. });
            if current_gen == generation && STATE.lock().connected {
                {
                    let mut s = STATE.lock();
                    s.connected = false;
                    s.pending_events.push_back(TsEvent::Disconnected {
                        reason: disconnect_reason_text(&reason),
                    });
                }
                if SFX_SUPPRESS_DISCONNECT.load(Ordering::Relaxed) {
                    // Kicked/banned: the kick/ban sound just played — keep
                    // the stream alive until it finished; no extra sound.
                    SFX_SUPPRESS_DISCONNECT.store(false, Ordering::Relaxed);
                    schedule_teardown_after_kick_sfx();
                } else if !user_initiated {
                    // Passive disconnect → connection_lost (disconnected is
                    // reserved for explicit user exit).
                    schedule_sfx_teardown(SFX_CONNECTION_LOST);
                }
                *COMMAND_TX.lock() = None;
            }
        }
        UxEvent::IdentityLevelIncreased { level } => {
            push_diag(&format!("identity level increased to {}", level));
        }
        _ => {}
    }
    false
}

/// Terminates the local state after the session ended without a user
/// request (supervisor exhausted / loop died). Sounds follow the kick/ban
/// suppression flag.
fn finalize_passive_disconnect(generation: u64, reason: &str) {
    let current_gen = crate::CONNECTION_GENERATION.load(Ordering::SeqCst);
    if current_gen != generation {
        return;
    }
    let mut s = STATE.lock();
    s.connected = false;
    s.disconnect_requested = false;
    s.pending_events.push_back(TsEvent::Disconnected {
        reason: reason.to_string(),
    });
    drop(s);
    if SFX_SUPPRESS_DISCONNECT.load(Ordering::Relaxed) {
        SFX_SUPPRESS_DISCONNECT.store(false, Ordering::Relaxed);
        schedule_teardown_after_kick_sfx();
    } else {
        schedule_sfx_teardown(SFX_CONNECTION_LOST);
    }
    *COMMAND_TX.lock() = None;
}

/// User-requested disconnect: queue the sound first (the handshake waits
/// for the server's ack), then close the session.
async fn do_disconnect(session: &Arc<Ts3Session>, generation: u64) {
    schedule_sfx_teardown(SFX_DISCONNECTED);
    let _ = session.disconnect(Some("leaving".to_string())).await;
    let current_gen = crate::CONNECTION_GENERATION.load(Ordering::SeqCst);
    if current_gen == generation {
        let mut s = STATE.lock();
        s.pending_events.push_back(TsEvent::Disconnected {
            reason: "User disconnected".into(),
        });
        s.connected = false;
        s.disconnect_requested = false;
        drop(s);
        *COMMAND_TX.lock() = None;
    }
}

async fn event_loop(
    session: Arc<Ts3Session>,
    mut events: EventStream,
    mut cmd_rx: tokio::sync::mpsc::UnboundedReceiver<Command>,
    generation: u64,
) {
    eprintln!("event_loop: started gen={}", generation);
    push_diag(&format!("event_loop: started (gen={})", generation));
    crate::EVENT_LOOP_ALIVE.store(true, Ordering::SeqCst);
    // `events` arrives pre-subscribed — do_connect creates the stream right
    // after the handshake so nothing the bus emitted during setup is lost.
    let mut voice_rx = session.conn().voice_sink_handle().subscribe();
    let mut recent = RecentClients::new();
    loop {
        // NOTE: no per-iteration cleanup of the "is talking" heartbeats here.
        // The maintenance task sweeps TALKING_CLIENTS on its 5s tick — this
        // loop runs once per voice packet and must stay cheap.
        // A newer connection owns STATE now — stop draining this old
        // session's events instead of writing them into the new roster.
        if crate::CONNECTION_GENERATION.load(Ordering::SeqCst) != generation {
            return;
        }
        if SWIPE_DISCONNECT.load(Ordering::SeqCst) {
            STATE.lock().disconnect_requested = true;
            SWIPE_DISCONNECT.store(false, Ordering::SeqCst);
        }
        let do_disconnect_now = STATE.lock().disconnect_requested;
        if do_disconnect_now {
            do_disconnect(&session, generation).await;
            return;
        }

        tokio::select! {
            ev = events.next() => {
                match ev {
                    Some(ev) => {
                        let ev = (*ev).clone();
                        let fut = handle_univox_event(ev, &session, &mut recent, generation);
                        match std::panic::AssertUnwindSafe(fut).catch_unwind().await {
                            Ok(resubscribe) => {
                                if resubscribe {
                                    // The supervisor swapped the connection
                                    // on a reconnect — the old sink channel
                                    // is closed.
                                    voice_rx = session.conn().voice_sink_handle().subscribe();
                                }
                            }
                            Err(p) => {
                                let msg = panic_msg(&p);
                                eprintln!("event handler PANICKED: {}", msg);
                                push_diag(&format!("event handler PANICKED: {}", msg));
                            }
                        }
                    }
                    None => {
                        // The event stream ended: the supervisor exhausted
                        // its attempts (Closed was delivered) or the session
                        // was dropped.
                        eprintln!(
                            "event_loop: event stream ended (gen={})",
                            generation
                        );
                        finalize_passive_disconnect(generation, "Connection closed by server");
                        return;
                    }
                }
            }
            v = voice_rx.recv() => match v {
                Ok(vd) => on_voice_data(vd),
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                    // The connection object was swapped; the Reconnected
                    // event renews the subscription.
                    continue;
                }
            },
            cmd = cmd_rx.recv() => {
                let Some(cmd) = cmd else { return };
                let fut = handle_command(cmd, &session, generation);
                match std::panic::AssertUnwindSafe(fut).catch_unwind().await {
                    Ok(exit) => {
                        if exit {
                            return;
                        }
                    }
                    Err(p) => {
                        let msg = panic_msg(&p);
                        eprintln!("command handler PANICKED: {}", msg);
                        push_diag(&format!("command handler PANICKED: {}", msg));
                    }
                }
            }
        }
    }
}

/// Executes one queued command against the session. Returns true when the
/// event loop should exit (user disconnect).
async fn handle_command(
    cmd: Command,
    session: &Arc<Ts3Session>,
    generation: u64,
) -> bool {
    match cmd {
        Command::SendMessage { target_mode, target_cid, message } => {
            let target = match target_mode {
                1 => MessageTarget::Direct(MemberId::from_u64(target_cid)),
                3 => MessageTarget::Server,
                _ => MessageTarget::Channel(ChannelId::from_u64(0)),
            };
            let result = session
                .send_message(target, &univox_core_ts3::message::MessageContent::Plain(message))
                .await;
            match result {
                Ok(_) => {
                    // Outbound chat sound (the server echoes the message
                    // back; the inbound sound skips our own echoes).
                    push_sfx(SFX_CHAT_OUTBOUND, "message sent");
                }
                Err(e) => {
                    // A send the server refused (missing send permission
                    // etc.) — tell Dart instead of dropping it silently.
                    let reason = error_text(&e);
                    push_diag(&format!("text message rejected: {}", reason));
                    STATE
                        .lock()
                        .pending_events
                        .push_back(TsEvent::SendFailed { error: reason });
                }
            }
        }
        Command::MoveChannel { client_id, channel_id, password, token } => {
            let is_own = client_id as u32 == self_clid(session) as u32;
            // TS3 expects cpw as base64(sha1(password)); never send
            // plaintext over the wire.
            let mut command = Ts3Command::new("clientmove")
                .param("clid", client_id)
                .param("cid", channel_id);
            if let Some(pw) = password.as_deref().filter(|p| !p.is_empty()) {
                command = command.param("cpw", hash_password(pw));
            }
            match session.exec(command).await {
                Ok(_) => {
                    if let Some(t) = token.as_deref() {
                        push_perm_op(t, true, None);
                    }
                }
                Err(e) => {
                    if is_own && ts3_error_code(&e) == Some(TS3_ERR_CHANNEL_INVALID_PASSWORD) {
                        STATE
                            .lock()
                            .pending_events
                            .push_back(TsEvent::MoveRejected {
                                channel_id: channel_id as u32,
                            });
                    }
                    if let Some(t) = token.as_deref() {
                        push_perm_op(t, false, Some(error_text(&e)));
                    } else if !is_own {
                        push_diag(&format!(
                            "move client {}: {}",
                            client_id,
                            error_text(&e)
                        ));
                    }
                }
            }
        }
        Command::SetMuted { input, output } => {
            // Record the intent before the send: the Reconnected handler
            // re-applies it, even if this very update was lost.
            let (prev_in, prev_out) = {
                let mut s = STATE.lock();
                let prev = (s.self_input_muted, s.self_output_muted);
                s.self_input_muted = input;
                s.self_output_muted = output;
                prev
            };
            // Only the changed half goes into the clientupdate: the server
            // echoes every included key and the MemberUpdated handler plays
            // one sound per echoed key — sending both toggles both sounds.
            let in_changed = input != prev_in;
            let out_changed = output != prev_out;
            if in_changed || out_changed {
                let _ = session
                    .update_self(SelfUpdate {
                        input_muted: in_changed.then_some(input),
                        output_muted: out_changed.then_some(output),
                        ..Default::default()
                    })
                    .await;
            }
        }
        Command::SetAway { away } => {
            STATE.lock().self_away = away;
            let _ = session
                .update_self(SelfUpdate {
                    away: Some(away),
                    away_message: if away { Some("Away".into()) } else { None },
                    ..Default::default()
                })
                .await;
        }
        Command::SendPoke { client_id, message } => {
            if let Err(e) = session
                .poke(&MemberId::from_u64(client_id as u64), &message)
                .await
            {
                push_diag(&format!("poke client {}: {}", client_id, error_text(&e)));
            }
        }
        Command::KickClient { client_id, from_server, reason, token } => {
            if client_id as u32 == self_clid(session) as u32 {
                // Self-protection: never kick ourselves even if the UI
                // somehow offered the action.
                push_diag("kick client: skipped (cannot kick self)");
                if let Some(t) = token {
                    push_perm_op(&t, false, Some("cannot kick yourself".into()));
                }
            } else {
                push_diag(&format!(
                    "kick client {} (from_server={}): sent",
                    client_id, from_server
                ));
                let result = session
                    .kick_member(
                        &MemberId::from_u64(client_id as u64),
                        !from_server,
                        if reason.is_empty() { None } else { Some(reason.as_str()) },
                    )
                    .await;
                let ok = result.is_ok();
                let err = result.as_ref().err().map(error_text);
                match token {
                    Some(t) => push_perm_op(&t, ok, err),
                    None => {
                        if let Some(e) = err {
                            push_diag(&format!("kick client {}: {}", client_id, e));
                        }
                    }
                }
            }
        }
        Command::BanClient { client_id, time_seconds, reason, token } => {
            if reason.is_empty() && time_seconds == 0 {
                push_diag("ban client: skipped (no reason / permanent-by-accident)");
                if let Some(t) = token {
                    push_perm_op(&t, false, Some("skip: empty reason (permanent ban)".into()));
                }
            } else if client_id as u32 == self_clid(session) as u32 {
                push_diag("ban client: skipped (cannot ban self)");
                if let Some(t) = token {
                    push_perm_op(&t, false, Some("cannot ban yourself".into()));
                }
            } else {
                push_diag(&format!("ban client {} ({}s): sent", client_id, time_seconds));
                let result = session
                    .ban_member(
                        &MemberId::from_u64(client_id as u64),
                        if time_seconds > 0 {
                            Some(Duration::from_secs(time_seconds as u64))
                        } else {
                            None // permanent ban
                        },
                        Some(reason.as_str()),
                    )
                    .await;
                let ok = result.is_ok();
                let err = result.as_ref().err().map(error_text);
                match token {
                    Some(t) => push_perm_op(&t, ok, err),
                    None => {
                        if let Some(e) = err {
                            push_diag(&format!("ban client {}: {}", client_id, e));
                        }
                    }
                }
            }
        }
        // ── Channel management ───────────────────────────────────────
        Command::ChannelCreate { args, token } => {
            let mut extra: std::collections::BTreeMap<String, String> = std::collections::BTreeMap::new();
            // Family limits: -1 inherited, 0 unlimited, >0 limit — mapped to
            // the wire flags.
            match args.max_family_clients {
                Some(0) => {
                    extra.insert(
                        "channel_flag_maxfamilyclients_unlimited".into(),
                        "1".into(),
                    );
                }
                Some(f) if f < 0 => {
                    extra.insert(
                        "channel_flag_inherited_maxfamilyclients".into(),
                        "1".into(),
                    );
                }
                Some(f) => {
                    extra.insert("channel_maxfamilyclients".into(), f.to_string());
                }
                None => {}
            }
            if args.max_clients == Some(0) {
                extra.insert("channel_flag_maxclients_unlimited".into(), "1".into());
            }
            let permanence = if args.is_permanent.unwrap_or(false) {
                Permanence::Permanent
            } else if args.is_semi_permanent.unwrap_or(false) {
                Permanence::SemiPermanent
            } else {
                Permanence::Temporary
            };
            let options = ChannelOptions {
                kind: univox_core_ts3::model::ChannelKind::Voice,
                name: args.name.clone().unwrap_or_default(),
                parent: Some(ChannelId::from_u64(args.parent_id.unwrap_or(0) as u64)),
                topic: args.topic.clone().filter(|t| !t.is_empty()),
                description: args.description.clone().filter(|d| !d.is_empty()),
                password: args.password.clone().filter(|p| !p.is_empty()),
                user_limit: args.max_clients.filter(|n| *n > 0).map(|n| n as u64),
                default_channel: args.is_default.unwrap_or(false),
                permanence,
                delete_delay: args.delete_delay.map(|v| Duration::from_secs(v as u64)),
                extra,
            };
            push_diag(&format!(
                "channel create under {}: sent",
                args.parent_id.unwrap_or(0)
            ));
            let result = session.create_channel(options).await;
            match result {
                Ok(_) => push_perm_op(&token, true, None),
                Err(e) => push_perm_op(&token, false, Some(error_text(&e))),
            }
        }
        Command::ChannelEdit { channel_id, args, token } => {
            let mut extra: std::collections::BTreeMap<String, String> = std::collections::BTreeMap::new();
            match args.max_family_clients {
                Some(0) => {
                    extra.insert(
                        "channel_flag_maxfamilyclients_unlimited".into(),
                        "1".into(),
                    );
                }
                Some(f) if f < 0 => {
                    extra.insert(
                        "channel_flag_inherited_maxfamilyclients".into(),
                        "1".into(),
                    );
                }
                Some(f) => {
                    extra.insert("channel_maxfamilyclients".into(), f.to_string());
                }
                None => {}
            }
            match args.max_clients {
                Some(0) => {
                    extra.insert("channel_flag_maxclients_unlimited".into(), "1".into());
                }
                Some(n) if n > 0 => {
                    extra.insert("channel_maxclients".into(), n.to_string());
                }
                _ => {}
            }
            // password: None = untouched, Some("") = clear, Some(p) = set.
            match &args.password {
                Some(p) if p.is_empty() => {
                    extra.insert("channel_flag_password".into(), "0".into());
                }
                Some(p) => {
                    extra.insert("channel_flag_password".into(), "1".into());
                    extra.insert("channel_password".into(), p.clone());
                }
                None => {}
            }
            if let Some(v) = args.is_permanent {
                extra.insert("channel_flag_permanent".into(), u8::from(v).to_string());
            }
            if let Some(v) = args.is_semi_permanent {
                extra.insert(
                    "channel_flag_semi_permanent".into(),
                    u8::from(v).to_string(),
                );
            }
            if let Some(v) = args.is_default {
                extra.insert("channel_flag_default".into(), u8::from(v).to_string());
            }
            if let Some(v) = args.delete_delay {
                extra.insert("channel_delete_delay".into(), v.to_string());
            }
            // Edit-only knobs ride the extra passthrough (channeledit).
            if let Some(v) = args.needed_talk_power {
                extra.insert("channel_needed_talk_power".into(), v.to_string());
            }
            if let Some(v) = args.order {
                extra.insert("channel_order".into(), v.to_string());
            }
            let options = ChannelOptions {
                kind: univox_core_ts3::model::ChannelKind::Voice,
                name: args.name.clone().unwrap_or_default(),
                topic: args.topic.clone(),
                description: args.description.clone(),
                ..Default::default()
            };
            push_diag(&format!("channel edit {}: sent", channel_id));
            let result = session
                .edit_channel(&ChannelId::from_u64(channel_id as u64), options)
                .await;
            match result {
                Ok(_) => push_perm_op(&token, true, None),
                Err(e) => push_perm_op(&token, false, Some(error_text(&e))),
            }
        }
        Command::ServerEdit { args, token } => {
            let mut command = Ts3Command::new("serveredit");
            if let Some(v) = &args.name {
                command = command.param("virtualserver_name", v);
            }
            // None = untouched, Some("") = clear, Some(p) = set (the server
            // hashes plaintext passwords on serveredit).
            if let Some(p) = &args.password {
                command = command.param("virtualserver_password", p);
            }
            if let Some(v) = args.max_clients {
                command = command.param("virtualserver_maxclients", v);
            }
            if let Some(v) = &args.welcome_message {
                command = command.param("virtualserver_welcomemessage", v);
            }
            push_diag("server edit: sent");
            let result = session.exec(command).await;
            match result {
                Ok(_) => push_perm_op(&token, true, None),
                Err(e) => push_perm_op(&token, false, Some(error_text(&e))),
            }
        }
        Command::ChannelDelete { channel_id, force, token } => {
            push_diag(&format!(
                "channel delete {} (force={}): sent",
                channel_id, force
            ));
            let result = session
                .delete_channel(&ChannelId::from_u64(channel_id as u64), force)
                .await;
            match result {
                Ok(_) => push_perm_op(&token, true, None),
                Err(e) => push_perm_op(&token, false, Some(error_text(&e))),
            }
        }
        Command::ChannelMove { channel_id, parent_id, order, token } => {
            push_diag(&format!(
                "channel move {} -> {} (order {:?}): sent",
                channel_id, parent_id, order
            ));
            // Omitting `order` appends the channel at the end (server
            // default) — the reason this is an exec instead of the typed
            // move_channel (which always sends order=0).
            let mut command = Ts3Command::new("channelmove")
                .param("cid", channel_id as u64)
                .param("cpid", parent_id as u64);
            if let Some(o) = order {
                command = command.param("order", o as u64);
            }
            match session.exec(command).await {
                Ok(_) => push_perm_op(&token, true, None),
                Err(e) => push_perm_op(&token, false, Some(error_text(&e))),
            }
        }
        // ── Permission management ────────────────────────────────────
        Command::ServerGroupAddClient { sgid, dbid, token } => {
            let result = session
                .assign_role(&MemberId::from_u64(dbid), &univox_core_ts3::id::RoleId::from_u64(sgid))
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::ServerGroupDelClient { sgid, dbid, token } => {
            let result = session
                .revoke_role(&MemberId::from_u64(dbid), &univox_core_ts3::id::RoleId::from_u64(sgid))
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::ChannelGroupSet { cgid, cid, dbid, token } => {
            let result = session
                .exec(
                    Ts3Command::new("channelgroupaddclient")
                        .param("cgid", cgid)
                        .param("cid", cid)
                        .param("cldbid", dbid),
                )
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::ChannelGroupClear { cid, dbid, token } => {
            let result = session
                .exec(
                    Ts3Command::new("channelgroupdelclient")
                        .param("cid", cid)
                        .param("cldbid", dbid),
                )
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::GrantChannelPerm { cid, dbid, permsid, value, token } => {
            let result = session
                .exec(
                    Ts3Command::new("channelclientaddperm")
                        .param("cid", cid)
                        .param("cldbid", dbid)
                        .param("permsid", &permsid)
                        .param("permvalue", value),
                )
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::RevokeChannelPerm { cid, dbid, permsid, token } => {
            let result = session
                .exec(
                    Ts3Command::new("channelclientdelperm")
                        .param("cid", cid)
                        .param("cldbid", dbid)
                        .param("permsid", &permsid),
                )
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::GrantServerPerm { dbid, permsid, value, token } => {
            let result = session
                .exec(
                    Ts3Command::new("clientaddperm")
                        .param("cldbid", dbid)
                        .param("permsid", &permsid)
                        .param("permvalue", value),
                )
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::RevokeServerPerm { dbid, permsid, token } => {
            let result = session
                .exec(
                    Ts3Command::new("clientdelperm")
                        .param("cldbid", dbid)
                        .param("permsid", &permsid),
                )
                .await;
            push_perm_op(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::RefreshGroups => {
            refresh_group_lists(session).await;
            push_diag("perm: re-requested server/channel group lists");
        }
        Command::SyncRoster { probe_channels, probe_clients } => {
            // Best-effort re-request of the dumps the mirror is still
            // missing; apply_rows feeds the response directly into the
            // book and refresh_roster publishes it to Dart immediately.
            let mut applied = false;
            if probe_channels {
                match session.exec(Ts3Command::new("channellist").opt("topic")).await {
                    Ok(rows) => {
                        push_diag(&format!("roster probe: channellist {} rows", rows.len()));
                        session.apply_rows("channellist", rows);
                        applied = true;
                    }
                    Err(e) => push_diag(&format!(
                        "roster probe: channellist failed: {}",
                        error_text(&e)
                    )),
                }
            }
            if probe_clients {
                match session
                    .exec(
                        Ts3Command::new("clientlist")
                            .opt("uid")
                            .opt("away")
                            .opt("voice")
                            .opt("groups"),
                    )
                    .await
                {
                    Ok(rows) => {
                        push_diag(&format!("roster probe: clientlist {} rows", rows.len()));
                        session.apply_rows("clientlist", rows);
                        applied = true;
                    }
                    Err(e) => push_diag(&format!(
                        "roster probe: clientlist failed: {}",
                        error_text(&e)
                    )),
                }
            }
            if applied {
                refresh_roster(&session.book(), generation);
            }
        }
        Command::UsePrivilegeKey { token, op_token } => {
            // Redeem a privilege key after connecting — the same command the
            // official client sends for "Use Privilege Key".
            let result = session.use_privilege_key(&token).await;
            push_perm_op(
                &op_token,
                result.is_ok(),
                result.as_ref().err().map(error_text),
            );
        }
        Command::OwnPermList => {
            refresh_own_perms(session).await;
        }
        // ── File transfers ───────────────────────────────────────────
        Command::RtmpRefreshStreams => {}
        Command::RtmpPublishInit { token, .. }
        | Command::RtmpPublishFile { token, .. }
        | Command::RtmpPlayInit { token, .. } => {
            STATE.lock().pending_events.push_back(TsEvent::RtmpTicket {
                token,
                ok: false,
                ticket: None,
                error: Some("RTMP streaming requires a Univox server".into()),
                error_code: Some(4099),
            });
        }
        Command::RtmpStop { token, .. } => {
            STATE.lock().pending_events.push_back(TsEvent::RtmpOp {
                token,
                ok: false,
                error: Some("RTMP streaming requires a Univox server".into()),
            });
        }
        Command::FtList { cid, path, password, token } => {
            push_diag(&format!("ft list {}: request cid={} path={}", token, cid, path));
            let result = session
                .list_files(&ChannelId::from_u64(cid), &path, password.as_deref())
                .await;
            match result {
                Ok(rows) => {
                    let entries: Vec<TsFtEntry> = rows
                        .iter()
                        .map(|r| TsFtEntry {
                            name: r.get("name").unwrap_or("").to_string(),
                            size: r.get("size").and_then(|v| v.parse().ok()).unwrap_or(0),
                            // Unix seconds; -1 when the server sent none.
                            datetime: r
                                .get("datetime")
                                .and_then(|v| v.parse().ok())
                                .unwrap_or(-1),
                            // Wire type: 0 = directory, 1 = file (verified
                            // against a live 3.13.8 server — univox's
                            // create_dir_shows_in_listing test pins it).
                            is_file: r.get("type").map(|t| t == "1").unwrap_or(true),
                        })
                        .collect();
                    STATE
                        .lock()
                        .pending_events
                        .push_back(TsEvent::FtListing {
                            token,
                            entries,
                            error: None,
                        });
                }
                Err(e) => {
                    push_diag(&format!("ft list {}: {}", token, error_text(&e)));
                    STATE
                        .lock()
                        .pending_events
                        .push_back(TsEvent::FtListing {
                            token,
                            entries: vec![],
                            error: Some(error_text(&e)),
                        });
                }
            }
        }
        Command::FtCreateDir { cid, dirname, password, token } => {
            push_diag(&format!("ft mkdir {}: dirname={}", token, dirname));
            let result = session
                .create_dir(&ChannelId::from_u64(cid), &dirname, password.as_deref())
                .await;
            push_perm_op_like_ft(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::FtDelete { cid, names, password, token } => {
            push_diag(&format!("ft delete {}: {} path(s)", token, names.len()));
            // One typed call per entry (univox deletes a single file per
            // command); they run in order and the first failure decides the
            // reported result.
            let mut result: univox_core_ts3::error::Result<()> = Ok(());
            for name in &names {
                result = session
                    .delete_file(&ChannelId::from_u64(cid), name, password.as_deref())
                    .await;
                if result.is_err() {
                    break;
                }
            }
            push_perm_op_like_ft(&token, result.is_ok(), result.as_ref().err().map(error_text));
        }
        Command::FtDownload { cid, path, password, task_id } => {
            push_diag(&format!(
                "ft download task={} cid={} path={}",
                task_id, cid, path
            ));
            match session
                .download_file_stream(&ChannelId::from_u64(cid), &path, password.as_deref())
                .await
            {
                Ok(dl) => spawn_download_task(task_id, dl),
                Err(e) => crate::finish_ft_task(task_id, false, Some(error_text(&e))),
            }
        }
        Command::FtUpload { cid, path, password, task_id } => {
            push_diag(&format!(
                "ft upload task={} cid={} path={}",
                task_id, cid, path
            ));
            let total = FT_TASKS
                .get(&task_id)
                .map(|t| t.total.load(Ordering::Relaxed))
                .unwrap_or(0);
            match session
                .upload_file_stream(
                    &ChannelId::from_u64(cid),
                    &path,
                    total,
                    password.as_deref(),
                )
                .await
            {
                Ok(up) => spawn_upload_task(task_id, up, {
                    FT_TASKS
                        .get(&task_id)
                        .map(|t| t.local_path.clone())
                        .unwrap_or_default()
                }),
                Err(e) => crate::finish_ft_task(task_id, false, Some(error_text(&e))),
            }
        }
        Command::Disconnect => {
            do_disconnect(session, generation).await;
            return true;
        }
        Command::SendAudio { data } => {
            // While the entry sound is on the air the live mic is suppressed
            // (analyze-only keeps the level meter and VAD learning alive) —
            // injected and live packets must not interleave.
            if ENTRY_SOUND_PLAYING.load(Ordering::Relaxed) {
                MIC_PIPELINE.lock().analyze_only(&data);
                return false;
            }
            // The pipeline decides (VAD), gains (AGC + slider) and encodes;
            // only the network sends happen out here, so the session is
            // never touched under the pipeline lock.
            let bursts = {
                let mut pipe = MIC_PIPELINE.lock();
                pipe.push_samples(&data);
                let mut bursts = Vec::new();
                while let Some(burst) = pipe.next_burst() {
                    let done = burst.packets.is_empty();
                    bursts.push(burst);
                    if done {
                        break;
                    }
                }
                bursts
            };
            let conn = session.conn();
            for burst in bursts {
                let n = burst.packets.len();
                for (i, (_seq, opus)) in burst.packets.into_iter().enumerate() {
                    // Recording tap: our own uplink frames, back-filled so
                    // keys stay strictly ascending across a preroll burst.
                    // Skipped when the back-fill would underflow (the very
                    // first frames of a session).
                    let slot = PLAYED_SAMPLES.load(Ordering::Relaxed) / FRAME_SIZE;
                    let back = (n - 1 - i) as u64;
                    if slot >= back {
                        recording::push_mic(slot - back, &opus);
                    }
                    // Codec byte + opus payload; the connection actor
                    // prepends the voice sequence id.
                    let mut content = Vec::with_capacity(1 + opus.len());
                    content.push(univox_ts3_proto::CODEC_OPUS_VOICE);
                    content.extend_from_slice(&opus);
                    conn.send_voice(content, PacketType::Voice).await;
                    crate::VOICE_ACTIVE.store(true, Ordering::Relaxed);
                }
            }
        }
        Command::PlayEntrySound { data, echo } => {
            // Broadcast the user's entry sound. Local echo first (only when
            // the user wants it): install the samples as SFX kind 38 and
            // let the output mixer play them (the same path the settings
            // preview uses). The uplink is paced from a dedicated task so
            // this loop keeps servicing events and commands meanwhile; the
            // connection actor assigns the voice sequence numbers, as for
            // SendAudio.
            ENTRY_SOUND_PLAYING.store(true, Ordering::Relaxed);
            if echo {
                let guard = crate::SFX_SAMPLES.load();
                let mut next = (**guard).clone();
                drop(guard);
                next[(SFX_ENTRY_SOUND - 1) as usize] =
                    Some(std::sync::Arc::new(data.clone()));
                crate::SFX_SAMPLES.store(std::sync::Arc::new(next));
                if AUDIO_STREAM.lock().unwrap().0.is_none() {
                    restart_output_stream();
                }
                push_sfx(SFX_ENTRY_SOUND, "entry sound local echo");
            }
            let conn = session.conn();
            let total_ms = data.len() as u64 * 1000 / 48_000;
            RUNTIME.spawn(async move {
                match opus_rs::OpusEncoder::new(48000, 1, opus_rs::Application::Voip) {
                    Ok(mut encoder) => {
                        // A dead connection (disconnect mid-sound) or a fast
                        // reconnect would otherwise keep the stale task
                        // sending: bail out once the generation moved on.
                        let generation =
                            crate::CONNECTION_GENERATION.load(Ordering::SeqCst);
                        let mut enc_buf = [0u8; 4000];
                        let mut ticker = tokio::time::interval(Duration::from_millis(20));
                        ticker
                            .set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                        ticker.tick().await; // interval fires immediately — consume
                        for frame in entry_sound_frames(&data) {
                            if crate::CONNECTION_GENERATION.load(Ordering::SeqCst)
                                != generation
                            {
                                break;
                            }
                            match encoder.encode(frame, crate::vad::FRAME, &mut enc_buf) {
                                Ok(len) => {
                                    // Codec byte + opus payload, as in SendAudio.
                                    let mut content = Vec::with_capacity(1 + len);
                                    content.push(univox_ts3_proto::CODEC_OPUS_VOICE);
                                    content.extend_from_slice(&enc_buf[..len]);
                                    conn.send_voice(content, PacketType::Voice).await;
                                }
                                Err(e) => eprintln!("[entry] opus encode error: {}", e),
                            }
                            ticker.tick().await;
                        }
                    }
                    Err(e) => eprintln!("[entry] encoder error: {}", e),
                }
                ENTRY_SOUND_PLAYING.store(false, Ordering::Relaxed);
                eprintln!("[entry] broadcast finished ({}ms)", total_ms);
            });
        }
    }
    false
}

/// Parses a persisted TS3 identity JSON string (`{key, counter, max_counter}`),
/// falling back to a freshly generated identity when absent or malformed (such
/// as a legacy `uvx_...` UID written by a Univox-only build).
fn parse_or_create_ts3_identity(stored: Option<&str>) -> univox_ts3_proto::Identity {
    match stored.map(str::trim).filter(|s| !s.is_empty()) {
        Some(json) => match univox_ts3_proto::Identity::from_tsclientlib_json(json) {
            Ok(id) => id,
            Err(e) => {
                push_diag(&format!(
                    "TS3: stored identity is not valid TS3 JSON ({e}), generating fresh identity"
                ));
                univox_ts3_proto::Identity::create()
            }
        },
        None => univox_ts3_proto::Identity::create(),
    }
}

#[cfg(test)]
mod tests {
    use super::{has_complete_self, parse_or_create_ts3_identity, refresh_from_book};
    use crate::TsClient;
    use univox_core_ts3::Book;
    use univox_core_ts3::id::{ChannelId, MemberId};
    use univox_core_ts3::model::{Channel, Member};

    fn make_client(id: u32, channel_id: u32, nickname: &str) -> TsClient {
        TsClient {
            id,
            nickname: nickname.to_string(),
            channel_id,
            uid: None,
            avatar_hash: None,
            database_id: 0,
            away: false,
            input_muted: false,
            output_muted: false,
            client_type: 0,
            is_channel_commander: false,
            is_recording: false,
            is_priority_speaker: false,
            talk_power_granted: true,
            talk_power: 0,
            permission_hints: 0,
            server_groups: Vec::new(),
            server_group_names: Vec::new(),
            channel_group: 0,
            is_talking: false,
            volume: 0.0,
            pos_x: None,
            pos_y: None,
        }
    }

    #[test]
    fn has_complete_self_checks_id_channel_and_nickname() {
        assert!(!has_complete_self(&[], 7));
        assert!(!has_complete_self(&[make_client(7, 1, "Me")], 0));
        assert!(!has_complete_self(&[make_client(7, 0, "Me")], 7));
        assert!(!has_complete_self(&[make_client(7, 1, "")], 7));
        assert!(has_complete_self(&[make_client(7, 1, "Me")], 7));
    }

    #[test]
    fn refresh_from_book_completes_or_synthesizes_self_from_default_channel() {
        // Case 1: self exists in members with empty nickname and no channel_id.
        let book = Book::default();
        book.with_mut(|b| {
            b.channels.insert(
                ChannelId::from_u64(3),
                Channel {
                    id: ChannelId::from_u64(3),
                    name: "Lobby".into(),
                    is_default: true,
                    ..Default::default()
                },
            );
            b.self_member.member_id = Some(MemberId::from_u64(9));
            b.self_member.nickname = "Tester".into();
            b.members.insert(
                MemberId::from_u64(9),
                Member {
                    id: MemberId::from_u64(9),
                    nickname: String::new(),
                    channel_id: None,
                    ..Default::default()
                },
            );
        });
        let (channels, clients) = refresh_from_book(&book);
        assert_eq!(channels[0].client_count, 1);
        let me = clients.iter().find(|c| c.id == 9).expect("self in clients");
        assert_eq!(me.nickname, "Tester");
        assert_eq!(me.channel_id, 3);

        // Case 2: self is absent from members, but self_member + default channel exist.
        let book2 = Book::default();
        book2.with_mut(|b| {
            b.channels.insert(
                ChannelId::from_u64(4),
                Channel {
                    id: ChannelId::from_u64(4),
                    name: "Main".into(),
                    is_default: true,
                    ..Default::default()
                },
            );
            b.self_member.member_id = Some(MemberId::from_u64(11));
            b.self_member.nickname = "Solo".into();
        });
        let (channels2, clients2) = refresh_from_book(&book2);
        assert_eq!(channels2[0].client_count, 1);
        let me2 = clients2.iter().find(|c| c.id == 11).expect("synthesized self");
        assert_eq!(me2.nickname, "Solo");
        assert_eq!(me2.channel_id, 4);
    }

    #[test]
    fn preserves_valid_ts3_identity_json() {
        let original = univox_ts3_proto::Identity::create();
        let json = original.to_tsclientlib_json();
        let parsed = parse_or_create_ts3_identity(Some(&json));
        assert_eq!(parsed.to_tsclientlib_json(), json);
    }

    #[test]
    fn regenerates_identity_when_stored_value_is_missing_or_univox_uid() {
        for raw in [None, Some(""), Some("   "), Some("uvx_1234567890abcdef")] {
            let id = parse_or_create_ts3_identity(raw);
            let roundtrip = univox_ts3_proto::Identity::from_tsclientlib_json(
                &id.to_tsclientlib_json(),
            );
            assert!(roundtrip.is_ok(), "fresh fallback identity must serialize as valid TS3 JSON");
        }
    }
}

