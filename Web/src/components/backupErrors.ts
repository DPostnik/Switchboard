import type { StringKey } from '../i18n/strings'
import type { ColdSessionErrorCode } from '../protocol/types'

/** `BackupRemoteErrorCode` of the Mac. */
export const backupErrorText = new Map<string, StringKey>([
  ['auth_required', 'backupCodeAuth'], ['network', 'backupCodeNetwork'], ['quota_exceeded', 'backupCodeQuota'], ['rclone_not_installed', 'backupCodeRclone'],
  ['checksum_mismatch', 'backupCodeChecksum'], ['keychain_unavailable', 'backupCodeKeychain'],
])

/** The codes that stop the cloud backups until the user acts. */
export const backupAttentionCodes = ['auth_required', 'quota_exceeded', 'rclone_not_installed']

const coldSessionErrors: Record<ColdSessionErrorCode, StringKey> = {
  too_large: 'coldCodeTooLarge', key_export_required: 'coldCodeKeyExport', unsupported_provider: 'coldCodeProvider', unsupported_agent: 'coldCodeAgent',
  session_busy: 'coldCodeBusy', session_missing: 'coldCodeSessionMissing', remote_missing: 'coldCodeRemoteMissing', archive_damaged: 'coldCodeDamaged',
  key_missing: 'coldCodeKeyMissing', cancelled: 'coldCodeCancelled', failed: 'coldCodeFailed',
  auth_required: 'backupCodeAuth', network: 'backupCodeNetwork', quota_exceeded: 'backupCodeQuota', rclone_not_installed: 'backupCodeRclone',
  checksum_mismatch: 'backupCodeChecksum', keychain_unavailable: 'backupCodeKeychain',
}

/** A newer Mac can send codes this client does not know. */
export function coldSessionErrorText(code: string): StringKey {
  return Object.hasOwn(coldSessionErrors, code) ? coldSessionErrors[code as ColdSessionErrorCode] : 'coldCodeFailed'
}
