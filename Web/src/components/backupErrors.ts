import type { StringKey } from '../i18n/strings'

/** `BackupRemoteErrorCode` of the Mac. */
export const backupErrorText = new Map<string, StringKey>([
  ['auth_required', 'backupCodeAuth'], ['network', 'backupCodeNetwork'], ['quota_exceeded', 'backupCodeQuota'], ['rclone_not_installed', 'backupCodeRclone'],
  ['checksum_mismatch', 'backupCodeChecksum'], ['keychain_unavailable', 'backupCodeKeychain'],
])

/** The codes that stop the cloud backups until the user acts. */
export const backupAttentionCodes = ['auth_required', 'quota_exceeded', 'rclone_not_installed']
