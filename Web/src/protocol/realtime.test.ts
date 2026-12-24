import { expect, it } from 'vitest'
import { presentMacs } from './realtime'

const mac = (device: string, restart?: unknown) => ({ role: 'mac', device, ...(restart === undefined ? {} : { restart }) })

it('reads the Macs of the channel with the restart each one announces', () => {
  expect([...presentMacs({
    'mac:A': [mac('A')], 'mac:B': [mac('B', 'pending')], 'mac:C': [mac('C', 'restarting')],
    'mac:D': [mac('D', 'soon')], 'phone:E': [{ role: 'phone', device: 'E', restart: 'pending' }],
  })]).toEqual([['a', null], ['b', 'pending'], ['c', 'restarting'], ['d', null]])
})

it('ignores the restart of a dropped connection that lingers next to the current one', () => {
  expect(presentMacs({ 'mac:A': [mac('A', 'restarting'), mac('A')] }).get('a')).toBeNull()
  expect(presentMacs({ 'mac:A': [mac('A'), mac('A', 'restarting')] }).get('a')).toBeNull()
  expect(presentMacs({ 'mac:A': [mac('A', 'pending'), mac('A', 'pending')] }).get('a')).toBe('pending')
})
