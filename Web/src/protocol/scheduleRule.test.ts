import { afterEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { formatInZone, readableRule, scheduleText } from './scheduleRule'

const both = (rule: string) => (['ru', 'en'] as const).map((language) => { setLanguage(language); return readableRule(rule) })

describe('schedule rules', () => {
  afterEach(() => setLanguage('en'))

  it('says the known rules in both languages, as the Mac does', () => {
    expect(both('FREQ=MINUTELY')).toEqual(['Каждую минуту', 'Every minute'])
    expect(both('FREQ=MINUTELY;INTERVAL=15')).toEqual(['Каждые 15 мин.', 'Every 15 min'])
    expect(both('RRULE:FREQ=HOURLY;INTERVAL=1')).toEqual(['Каждый час', 'Every hour'])
    expect(both('FREQ=HOURLY;INTERVAL=6')).toEqual(['Каждые 6 ч.', 'Every 6 hr'])
    expect(both('FREQ=DAILY;BYHOUR=21,9;BYMINUTE=5;BYSECOND=0')).toEqual(['Ежедневно в 09:05, 21:05', 'Daily at 09:05, 21:05'])
    expect(both('FREQ=WEEKLY;BYDAY=FR,MO,TU,WE,TH;BYHOUR=9;BYMINUTE=0')).toEqual(['По будням в 09:00', 'Weekdays at 09:00'])
    expect(both('FREQ=WEEKLY;BYDAY=SU,SA;BYHOUR=9;BYMINUTE=0')).toEqual(['По выходным в 09:00', 'Weekends at 09:00'])
    expect(both('FREQ=WEEKLY;BYDAY=WE,MO;BYHOUR=9;BYMINUTE=30')).toEqual(['Пн, Ср в 09:30', 'Mon, Wed at 09:30'])
    expect(both('FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR,SA,SU;BYHOUR=9;BYMINUTE=0')).toEqual(['Ежедневно в 09:00', 'Daily at 09:00'])
    expect(both('')).toEqual(['Расписание недоступно', 'Schedule unavailable'])
  })

  it('leaves every other rule as it is', () => {
    for (const rule of [
      'RRULE:FREQ=MONTHLY;BYMONTHDAY=1', 'FREQ=HOURLY;BYMINUTE=5', 'FREQ=HOURLY;INTERVAL=0', 'FREQ=DAILY;INTERVAL=2;BYHOUR=9;BYMINUTE=0', 'FREQ=DAILY;BYHOUR=9',
      'FREQ=DAILY;BYHOUR=24;BYMINUTE=0', 'FREQ=DAILY;BYHOUR=9;BYMINUTE=0;BYSECOND=5', 'FREQ=DAILY;BYHOUR=1,2,3,4,5;BYMINUTE=0', 'FREQ=WEEKLY;BYHOUR=9;BYMINUTE=0',
      'FREQ=WEEKLY;BYDAY=1MO;BYHOUR=9;BYMINUTE=0', 'text',
    ]) expect(readableRule(rule)).toBe(rule)
  })

  it('tells a one-time, a manual and an unknown schedule apart', () => {
    setLanguage('en')
    const timeZone = 'Asia/Tokyo'
    expect(scheduleText({ scheduleOnce: '2030-01-01T20:00:00Z', timeZone })).toMatch(/^Jan 2, 2030, 05:00 AM$/)
    expect(scheduleText({ manual: true, timeZone })).toBe('Manual')
    expect(scheduleText({ timeZone: '' })).toBeNull()
    setLanguage('ru')
    expect(scheduleText({ manual: true, timeZone })).toBe('Вручную')
    expect(scheduleText({ scheduleOnce: '2030-01-01T20:00:00Z', timeZone })).toMatch(/2 янв\. 2030.*05:00/)
  })

  it('formats a date in the zone of the routine and survives an unknown one', () => {
    setLanguage('en')
    const now = Date.parse('2026-12-01T00:00:00Z')
    expect(formatInZone('2026-12-30T10:00:00Z', 'America/New_York', now)).toBe('Dec 30, 05:00 AM')
    expect(formatInZone('2026-12-30T10:00:00Z', 'Nowhere/City', now)).toContain('Dec 30')
    expect(formatInZone('bad', 'UTC')).toBeNull()
    expect(formatInZone(null, 'UTC')).toBeNull()
  })
})
