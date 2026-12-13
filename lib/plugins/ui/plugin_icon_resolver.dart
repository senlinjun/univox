import 'package:flutter/material.dart';

/// Static const mapping from manifest icon names to Material [IconData] so
/// release builds keep tree-shaking intact.
IconData resolvePluginIcon(String name) => switch (name) {
  'music_note' => Icons.music_note,
  'graphic_eq' => Icons.graphic_eq,
  'campaign' => Icons.campaign,
  'bolt' => Icons.bolt,
  'auto_awesome' => Icons.auto_awesome,
  'mic' => Icons.mic,
  'volume_up' => Icons.volume_up,
  'chat' => Icons.chat_bubble_outline,
  'waving_hand' => Icons.waving_hand,
  'tune' => Icons.tune,
  'play_arrow' => Icons.play_arrow,
  'stop' => Icons.stop,
  'star' => Icons.star_outline,
  'shield' => Icons.shield_outlined,
  'notifications' => Icons.notifications_outlined,
  'record_voice_over' => Icons.record_voice_over,
  'live_tv' => Icons.live_tv,
  _ => Icons.extension,
};
