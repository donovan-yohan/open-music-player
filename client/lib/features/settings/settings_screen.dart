import '../../shared/widgets/app_snack_bar.dart';

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart' as legacy_provider;
import 'package:url_launcher/url_launcher.dart';

import '../../core/auth/auth_state.dart' as session_auth;
import '../../core/api/api_client.dart';
import '../../core/api/catalog_api.dart';
import '../../core/discovery/takeout.dart';
import '../../core/cache/playback_cache_manager.dart';
import '../../core/download/download_state.dart';
import '../../core/commands/app_command.dart';
import '../../core/commands/command_shortcuts.dart';
import '../../core/models/settings_model.dart';
import '../../core/providers/settings_provider.dart';
import '../dj/dj_deck_copy.dart';
import '../../shared/formatters/byte_formatter.dart';
import 'listening_history_screen.dart';
import 'youtube_music_screen.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: const [
          _AccountSection(),
          SettingsPlaybackSection(),
          SettingsStorageSection(),
          _AppearanceSection(),
          _AboutSection(),
        ],
      ),
    );
  }
}

/// Section header widget
class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
      child: Text(
        title,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.bold,
            ),
      ),
    );
  }
}

/// Account section with email, logout, and delete account
class _AccountSection extends ConsumerWidget {
  const _AccountSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final authState = legacy_provider.Provider.of<session_auth.AuthState>(
      context,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionHeader('Account'),
        if (authState.hasLocalSession) ...[
          const ListTile(
            leading: Icon(Icons.account_circle_outlined),
            title: Text('Signed in'),
            subtitle: Text(
              'Your session stays on this installed app until logout.',
            ),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.fingerprint),
            title: const Text('Biometric/PIN unlock'),
            subtitle: Text(
              authState.biometricUnlockAvailable
                  ? 'Protect this installed app session with device unlock. This does not survive reinstall.'
                  : 'Device biometric or screen lock is not available on this platform.',
            ),
            value: authState.biometricUnlockEnabled,
            onChanged: authState.isLoading ||
                    !authState.biometricUnlockAvailable
                ? null
                : (enabled) => _setBiometricUnlock(context, authState, enabled),
          ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('Log out'),
            subtitle: const Text(
              'Clears tokens and biometric unlock enrollment',
            ),
            onTap: () => _showLogoutDialog(context),
          ),
          ListTile(
            leading: const Icon(Icons.devices_outlined),
            title: const Text('Connected devices'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => context.push('/devices'),
          ),
          ListTile(
            leading: const Icon(Icons.group_outlined),
            title: const Text('Jam'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => context.push('/jam'),
          ),
          ListTile(
            leading: const Icon(Icons.history),
            title: const Text('Listening history'),
            subtitle: const Text('Songs you played, newest first'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const ListeningHistoryScreen()),
            ),
          ),
          if (supportsTakeout && authState.isAuthenticated)
            ListTile(
              leading: const Icon(Icons.library_music_outlined),
              title: const Text('YouTube Music'),
              subtitle:
                  const Text('Import or manage Google Takeout preferences'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                final client = legacy_provider.Provider.of<ApiClient>(context,
                    listen: false);
                final discover =
                    await openMusicPreferences(context, CatalogApi(client));
                if (context.mounted && discover) context.go('/search');
              },
            ),
        ] else
          ListTile(
            leading: const Icon(Icons.login),
            title: const Text('Log in'),
            subtitle: const Text('Sign in to your account'),
            onTap: () => context.go('/login'),
          ),
        ListTile(
          leading: Icon(
            Icons.delete_forever,
            color: Theme.of(context).colorScheme.error,
          ),
          title: Text(
            'Delete account',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
          subtitle: const Text('Permanently delete your account and data'),
          onTap: () => _showDeleteAccountDialog(context),
        ),
      ],
    );
  }

  Future<void> _setBiometricUnlock(
    BuildContext context,
    session_auth.AuthState authState,
    bool enabled,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final success = await authState.setBiometricUnlockEnabled(enabled);

    if (!context.mounted) return;
    messenger.showSnackBar(
      AppSnackBar(
        content: Text(
          success
              ? enabled
                  ? 'Biometric unlock enabled for this installed app session.'
                  : 'Biometric unlock disabled.'
              : authState.error ?? 'Could not update biometric unlock.',
        ),
        backgroundColor: success ? null : Theme.of(context).colorScheme.error,
      ),
    );
  }

  void _showLogoutDialog(BuildContext context) {
    final parentContext = context;
    showDialog(
      context: parentContext,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Log out'),
        content: const Text('Are you sure you want to log out?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              _showLogoutOptionsDialog(parentContext);
            },
            child: const Text('Log out'),
          ),
        ],
      ),
    );
  }

  void _showLogoutOptionsDialog(BuildContext context) {
    final parentContext = context;
    final cacheManager = legacy_provider.Provider.of<PlaybackCacheManager?>(
      parentContext,
      listen: false,
    );

    showDialog(
      context: parentContext,
      builder: (dialogContext) => LogoutOptionsDialog(
        cacheManager: cacheManager,
        onConfirm: () async {
          if (parentContext.mounted) {
            await legacy_provider.Provider.of<session_auth.AuthState>(
              parentContext,
              listen: false,
            ).logout();
          }
          if (parentContext.mounted) {
            ScaffoldMessenger.of(parentContext).showSnackBar(
              const AppSnackBar(content: Text('Logged out successfully')),
            );
          }
        },
      ),
    );
  }

  void _showDeleteAccountDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete account'),
        content: const Text(
          'This feature is not yet available. Please contact support if you wish to delete your account.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }
}

@visibleForTesting
class LogoutOptionsDialog extends StatefulWidget {
  const LogoutOptionsDialog({
    super.key,
    required this.cacheManager,
    required this.onConfirm,
  });

  final PlaybackCacheManager? cacheManager;
  final Future<void> Function() onConfirm;

  @override
  State<LogoutOptionsDialog> createState() => _LogoutOptionsDialogState();
}

class _LogoutOptionsDialogState extends State<LogoutOptionsDialog> {
  bool _clearCache = false;

  @override
  Widget build(BuildContext context) {
    final cacheAvailable = widget.cacheManager != null;
    return AlertDialog(
      title: const Text('Logout options'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CheckboxListTile(
            title: const Text('Clear temporary playback audio'),
            subtitle: Text(
              cacheAvailable
                  ? 'Downloads and album artwork stay on this device.'
                  : 'Temporary playback audio is unavailable on this platform.',
            ),
            value: _clearCache,
            onChanged: cacheAvailable
                ? (value) => setState(() => _clearCache = value ?? false)
                : null,
            contentPadding: EdgeInsets.zero,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () async {
            Navigator.pop(context);
            if (_clearCache) {
              await widget.cacheManager!.clear();
            }
            await widget.onConfirm();
          },
          child: const Text('Confirm'),
        ),
      ],
    );
  }
}

/// Playback section: the default crossfade for untempo'd transitions and what
/// happens when the queue reaches its end.
@visibleForTesting
class SettingsPlaybackSection extends ConsumerWidget {
  const SettingsPlaybackSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final settingsNotifier = ref.read(settingsProvider.notifier);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionHeader('Playback'),
        ListTile(
          leading: const Icon(Icons.swap_horiz_outlined),
          title: const Text('Crossfade'),
          subtitle: Text(
            settings.crossfadeDuration == 0
                ? 'Off · tracks play end-to-start'
                : '${settings.crossfadeDuration} seconds for untempo’d tracks',
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              const Text('0s'),
              Expanded(
                child: Slider(
                  value: settings.crossfadeDuration.toDouble(),
                  min: 0,
                  max: 12,
                  divisions: 12,
                  label: settings.crossfadeDuration == 0
                      ? 'Off'
                      : '${settings.crossfadeDuration}s',
                  onChanged: (value) =>
                      settingsNotifier.setCrossfadeDuration(value.toInt()),
                ),
              ),
              const Text('12s'),
            ],
          ),
        ),
        SwitchListTile(
          key: const ValueKey('settings_dj_mode_toggle'),
          secondary: const Icon(Icons.graphic_eq),
          title: const Text('DJ mode (experimental)'),
          subtitle: const Text(
            'Adds the landscape deck to the player. The deck runs its own two '
            'audio voices alongside normal playback; turn this off to leave '
            'playback entirely on the standard engine. '
            '$djDeckSettingsRequirement',
          ),
          value: settings.djModeEnabled,
          onChanged: settingsNotifier.setDjModeEnabled,
        ),
        ListTile(
          key: const ValueKey('settings_swipe_queue_mode'),
          leading: const Icon(Icons.swipe_right_outlined),
          title: const Text('Swipe to queue'),
          subtitle: Text(
            '${settings.swipeQueueMode.displayName} · '
            '${settings.swipeQueueMode.description}',
          ),
          onTap: () => _showSwipeQueueModePicker(
            context,
            settings.swipeQueueMode,
            settingsNotifier,
          ),
        ),
        SwitchListTile(
          key: const ValueKey('settings_preserve_manual_queue'),
          secondary: const Icon(Icons.playlist_add_check),
          title: const Text('Keep queued songs'),
          subtitle: const Text(
            'Songs you queued by hand stay in the queue when you start a '
            'different playlist, album, or list, and play before it.',
          ),
          value: settings.preserveManualQueue,
          onChanged: settingsNotifier.setPreserveManualQueue,
        ),
        ListTile(
          key: const ValueKey('settings_end_of_queue'),
          leading: const Icon(Icons.all_inclusive_outlined),
          title: const Text('End of queue'),
          subtitle: Text(
            '${settings.endOfQueueMode.displayName} · '
            '${settings.endOfQueueMode.description}',
          ),
          onTap: () => _showEndOfQueuePicker(
            context,
            settings.endOfQueueMode,
            settingsNotifier,
          ),
        ),
      ],
    );
  }

  void _showSwipeQueueModePicker(
    BuildContext context,
    QueueInsertMode currentMode,
    SettingsNotifier notifier,
  ) {
    showDialog(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Swipe to queue'),
        children: QueueInsertMode.values.map((mode) {
          return RadioListTile<QueueInsertMode>(
            key: ValueKey('settings_swipe_queue_mode_${mode.name}'),
            title: Text(mode.displayName),
            subtitle: Text(mode.description),
            value: mode,
            groupValue: currentMode,
            onChanged: (value) {
              if (value != null) notifier.setSwipeQueueMode(value);
              Navigator.pop(context);
            },
          );
        }).toList(),
      ),
    );
  }

  void _showEndOfQueuePicker(
    BuildContext context,
    EndOfQueueMode currentMode,
    SettingsNotifier notifier,
  ) {
    showDialog(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('End of queue'),
        children: EndOfQueueMode.values.map((mode) {
          return RadioListTile<EndOfQueueMode>(
            key: ValueKey('settings_end_of_queue_${mode.name}'),
            title: Text(mode.displayName),
            subtitle: Text(mode.description),
            value: mode,
            groupValue: currentMode,
            onChanged: (value) {
              if (value != null) notifier.setEndOfQueueMode(value);
              Navigator.pop(context);
            },
          );
        }).toList(),
      ),
    );
  }
}

/// Storage section with cache management and downloads
@visibleForTesting
class SettingsStorageSection extends ConsumerStatefulWidget {
  const SettingsStorageSection({super.key});

  @override
  ConsumerState<SettingsStorageSection> createState() =>
      _SettingsStorageSectionState();
}

class _SettingsStorageSectionState
    extends ConsumerState<SettingsStorageSection> {
  PlaybackCacheManager? _cacheManager;
  Future<int>? _cacheSize;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final manager = legacy_provider.Provider.of<PlaybackCacheManager?>(context);
    if (!identical(manager, _cacheManager)) {
      _cacheManager = manager;
      _cacheSize = manager?.currentSizeBytes();
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloads = legacy_provider.Provider.of<DownloadState>(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionHeader('Storage'),
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: const Text('Cache size'),
          subtitle: FutureBuilder<int>(
            future: _cacheSize,
            builder: (context, snapshot) => Text(
              _cacheManager == null
                  ? 'Unavailable on this platform'
                  : snapshot.hasData
                      ? formatBytes(snapshot.data!)
                      : 'Calculating...',
            ),
          ),
          trailing: TextButton(
            key: const ValueKey('settings_clear_cache'),
            onPressed: _cacheManager == null
                ? null
                : () => _showClearCacheDialog(context, _cacheManager!),
            child: const Text('Clear'),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.download_outlined),
          title: const Text('Downloads'),
          subtitle: Text(
            'Manage downloaded music • ${downloads.formattedTotalSize}',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => context.push('/downloads'),
        ),
      ],
    );
  }

  void _showClearCacheDialog(
    BuildContext context,
    PlaybackCacheManager manager,
  ) {
    final parentContext = context;
    showDialog(
      context: parentContext,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Clear cache'),
        content: const Text(
          'This removes temporary playback audio. Downloaded music and album artwork are not affected.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              final result = await manager.clear();
              if (!mounted || !parentContext.mounted) return;
              setState(() {
                _cacheSize = manager.currentSizeBytes();
              });
              ScaffoldMessenger.of(
                parentContext,
              ).showSnackBar(AppSnackBar(
                content: Text(
                  result.isComplete
                      ? 'Cache cleared'
                      : result.failedFiles > 0
                          ? 'Some cached audio could not be removed'
                          : result.deferredFiles > 0
                              ? 'In-use audio will clear after playback releases it'
                              : 'Cache clearing is finishing',
                ),
              ));
            },
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }
}

/// Appearance section with theme selection
class _AppearanceSection extends ConsumerWidget {
  const _AppearanceSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final settingsNotifier = ref.read(settingsProvider.notifier);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionHeader('Appearance'),
        ListTile(
          leading: const Icon(Icons.palette_outlined),
          title: const Text('Theme'),
          subtitle: Text(settings.themeMode.displayName),
          onTap: () =>
              _showThemePicker(context, settings.themeMode, settingsNotifier),
        ),
        ListTile(
          leading: const Icon(Icons.music_note_outlined),
          title: const Text('Key notation'),
          subtitle: Text(settings.keyNotation.displayName),
          onTap: () => _showKeyNotationPicker(
            context,
            settings.keyNotation,
            settingsNotifier,
          ),
        ),
      ],
    );
  }

  void _showThemePicker(
    BuildContext context,
    AppThemeMode currentMode,
    SettingsNotifier notifier,
  ) {
    showDialog(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Theme'),
        children: AppThemeMode.values.map((mode) {
          return RadioListTile<AppThemeMode>(
            title: Text(mode.displayName),
            value: mode,
            groupValue: currentMode,
            onChanged: (value) {
              if (value != null) {
                notifier.setThemeMode(value);
              }
              Navigator.pop(context);
            },
          );
        }).toList(),
      ),
    );
  }

  void _showKeyNotationPicker(
    BuildContext context,
    KeyNotation currentNotation,
    SettingsNotifier notifier,
  ) {
    showDialog(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Key notation'),
        children: KeyNotation.values.map((notation) {
          return RadioListTile<KeyNotation>(
            title: Text(notation.displayName),
            subtitle: Text(
              notation == KeyNotation.camelot ? '8A, 11B' : 'Am, F# major',
            ),
            value: notation,
            groupValue: currentNotation,
            onChanged: (value) {
              if (value != null) notifier.setKeyNotation(value);
              Navigator.pop(context);
            },
          );
        }).toList(),
      ),
    );
  }
}

/// About section with app info and legal links
class _AboutSection extends StatelessWidget {
  const _AboutSection();

  static const _sourceRef = String.fromEnvironment(
    'OMP_SOURCE_REF',
    defaultValue: 'unknown',
  );
  static const _buildId = String.fromEnvironment(
    'OMP_BUILD_ID',
    defaultValue: 'dev',
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionHeader('About'),
        FutureBuilder<PackageInfo>(
          future: PackageInfo.fromPlatform(),
          builder: (context, snapshot) {
            final version = snapshot.data?.version ?? '...';
            final buildNumber = snapshot.data?.buildNumber ?? '';
            return ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('Version'),
              subtitle: Text(
                '$version${buildNumber.isNotEmpty ? ' ($buildNumber)' : ''}',
              ),
            );
          },
        ),
        const ListTile(
          leading: Icon(Icons.numbers_outlined),
          title: Text('Build'),
          subtitle: Text('$_sourceRef · $_buildId'),
        ),
        ListTile(
          leading: const Icon(Icons.cloud_outlined),
          title: const Text('API endpoint'),
          subtitle: Text(ApiClient.baseUrl),
        ),
        ListTile(
          leading: const Icon(Icons.keyboard_outlined),
          title: const Text('Keyboard shortcuts'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Actions.invoke(
            context,
            const CommandIntent(CommandId.showShortcutHelp),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.code_outlined),
          title: const Text('Open source licenses'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () =>
              showLicensePage(context: context, applicationName: 'Sound Q'),
        ),
        ListTile(
          leading: const Icon(Icons.privacy_tip_outlined),
          title: const Text('Privacy policy'),
          trailing: const Icon(Icons.open_in_new, size: 18),
          onTap: () => _launchUrl('https://openmusicplayer.app/privacy'),
        ),
        ListTile(
          leading: const Icon(Icons.description_outlined),
          title: const Text('Terms of service'),
          trailing: const Icon(Icons.open_in_new, size: 18),
          onTap: () => _launchUrl('https://openmusicplayer.app/terms'),
        ),
        const SizedBox(height: 32),
      ],
    );
  }

  Future<void> _launchUrl(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }
}
