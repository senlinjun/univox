import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// User profile preferences persisted via SharedPreferences.
///
/// Tracks the global default nickname used when connecting to servers that do
/// not specify their own nickname, and whether the first-launch prompt has
/// already been shown.
class UserSettingsState {
  static const String fallbackNickname = 'TeamSpeakUser';

  final String defaultNickname;
  final bool hasPrompted;
  final bool loaded;

  const UserSettingsState({
    this.defaultNickname = '',
    this.hasPrompted = false,
    this.loaded = false,
  });

  String get effectiveDefaultNickname {
    final trimmed = defaultNickname.trim();
    return trimmed.isNotEmpty ? trimmed : fallbackNickname;
  }

  UserSettingsState copyWith({
    String? defaultNickname,
    bool? hasPrompted,
    bool? loaded,
  }) => UserSettingsState(
    defaultNickname: defaultNickname ?? this.defaultNickname,
    hasPrompted: hasPrompted ?? this.hasPrompted,
    loaded: loaded ?? this.loaded,
  );
}

class UserSettingsNotifier extends Notifier<UserSettingsState> {
  static const _kDefaultNickname = 'default_nickname';
  static const _kPrompted = 'default_nickname_prompted';

  Future<void>? _loadFuture;
  bool _mutated = false;

  @override
  UserSettingsState build() {
    _mutated = false;
    _loadFuture = _load();
    return const UserSettingsState();
  }

  /// Resolves once the initial SharedPreferences read has finished.
  Future<void> ensureLoaded() => _loadFuture ??= _load();

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (_mutated) return;
    final saved = (prefs.getString(_kDefaultNickname) ?? '').trim();
    final prompted = prefs.getBool(_kPrompted) ?? false;
    state = UserSettingsState(
      defaultNickname: saved,
      hasPrompted: prompted || saved.isNotEmpty,
      loaded: true,
    );
  }

  /// Persists [nickname] (trimmed) as the default username and marks the
  /// first-launch prompt as completed.
  Future<void> setDefaultNickname(String nickname) async {
    _mutated = true;
    final trimmed = nickname.trim();
    state = UserSettingsState(
      defaultNickname: trimmed,
      hasPrompted: true,
      loaded: true,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDefaultNickname, trimmed);
    await prefs.setBool(_kPrompted, true);
  }

  /// Marks the first-launch prompt as completed without changing the saved
  /// default username.
  Future<void> markPrompted() async {
    _mutated = true;
    state = state.copyWith(hasPrompted: true, loaded: true);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kPrompted, true);
  }
}

final userSettingsProvider =
    NotifierProvider<UserSettingsNotifier, UserSettingsState>(
      UserSettingsNotifier.new,
    );
