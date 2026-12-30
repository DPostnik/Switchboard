// Schedules of routines in words, mirroring `JobSchedule.readable` in JobScheduler.swift.
import { locale, t } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteRoutine } from './types'

const days = [
  ['MO', 'Пн', 'Mon'], ['TU', 'Вт', 'Tue'], ['WE', 'Ср', 'Wed'], ['TH', 'Чт', 'Thu'], ['FR', 'Пт', 'Fri'], ['SA', 'Сб', 'Sat'], ['SU', 'Вс', 'Sun'],
] as const
const dailyFields = new Set(['FREQ', 'INTERVAL', 'BYHOUR', 'BYMINUTE', 'BYSECOND', 'BYDAY'])

/** Sorted numbers without repeats; null when one is missing or out of range. */
function numbers(raw: string | undefined, max: number): number[] | null {
  const parts = raw?.split(',') ?? []
  if (!parts.length || !parts.every((part) => /^\d+$/.test(part) && Number(part) <= max)) return null
  return [...new Set(parts.map(Number))].sort((a, b) => a - b)
}

/** "Weekdays at 09:00"; a rule of another form comes back unchanged. */
export function readableRule(rule: string): string {
  if (!rule) return s('scheduleUnavailable')
  const fields = new Map(rule.replace(/^RRULE:/, '').split(';').flatMap((part): [string, string][] => {
    const at = part.indexOf('=')
    return at > 0 && at < part.length - 1 ? [[part.slice(0, at), part.slice(at + 1)]] : []
  }))
  const frequency = fields.get('FREQ'), interval = fields.get('INTERVAL') ?? '1'
  if (frequency === 'HOURLY' || frequency === 'MINUTELY') {
    const count = /^\d+$/.test(interval) ? Number(interval) : 0
    if (count < 1 || [...fields.keys()].some((key) => key !== 'FREQ' && key !== 'INTERVAL')) return rule
    if (frequency === 'HOURLY') return count === 1 ? t('Каждый час', 'Every hour') : t(`Каждые ${count} ч.`, `Every ${count} hr`)
    return count === 1 ? t('Каждую минуту', 'Every minute') : t(`Каждые ${count} мин.`, `Every ${count} min`)
  }
  if (frequency !== 'DAILY' && frequency !== 'WEEKLY') return rule
  const hours = numbers(fields.get('BYHOUR'), 23), minutes = numbers(fields.get('BYMINUTE'), 59)
  if (interval !== '1' || [...fields.keys()].some((key) => !dailyFields.has(key)) || (fields.get('BYSECOND') ?? '0') !== '0' || !hours || !minutes) return rule
  const times = hours.flatMap((hour) => minutes.map((minute) => `${String(hour).padStart(2, '0')}:${String(minute).padStart(2, '0')}`))
  if (times.length > 4) return rule
  const time = times.join(', ')
  const chosen = new Set(fields.get('BYDAY')?.split(','))
  if ([...chosen].some((code) => !days.some(([day]) => day === code)) || (frequency === 'WEEKLY' && chosen.size === 0)) return rule
  const listed = days.filter(([code]) => chosen.has(code)), codes = listed.map(([code]) => code).join()
  if (listed.length === 0 || listed.length === 7) return t(`Ежедневно в ${time}`, `Daily at ${time}`)
  if (codes === 'MO,TU,WE,TH,FR') return t(`По будням в ${time}`, `Weekdays at ${time}`)
  if (codes === 'SA,SU') return t(`По выходным в ${time}`, `Weekends at ${time}`)
  const labels = listed.map(([, ru, en]) => t(ru, en)).join(', ')
  return t(`${labels} в ${time}`, `${labels} at ${time}`)
}

/** Date and time in the routine's own time zone, as on the Mac; the browser's zone when that one is not known. */
export function formatInZone(iso: string | null | undefined, timeZone: string, now = Date.now()): string | null {
  const date = new Date(iso ?? Number.NaN)
  if (!Number.isFinite(date.getTime())) return null
  const options: Intl.DateTimeFormatOptions = {
    day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', ...(date.getFullYear() === new Date(now).getFullYear() ? {} : { year: 'numeric' }),
  }
  try {
    return date.toLocaleString(locale(), { ...options, timeZone: timeZone || undefined })
  } catch {
    return date.toLocaleString(locale(), options)
  }
}

/** When a routine runs; null when an older Mac does not send its schedule. */
export function scheduleText(routine: Pick<RemoteRoutine, 'manual' | 'scheduleRule' | 'scheduleOnce' | 'timeZone'>): string | null {
  if (routine.scheduleOnce) return formatInZone(routine.scheduleOnce, routine.timeZone) ?? routine.scheduleOnce
  if (routine.scheduleRule) return readableRule(routine.scheduleRule)
  return routine.manual ? s('scheduleManual') : null
}
