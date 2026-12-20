import { useRef, useSyncExternalStore } from 'react'
import type { EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'

/** Shallow equality for flat selector result objects. */
export function shallowEqual<T extends Record<string, unknown>>(a: T, b: T): boolean {
  if (Object.is(a, b)) return true
  const keysA = Object.keys(a)
  const keysB = Object.keys(b)
  if (keysA.length !== keysB.length) return false
  for (const key of keysA) {
    if (!Object.prototype.hasOwnProperty.call(b, key) || !Object.is(a[key], b[key])) return false
  }
  return true
}

/** Subscribes to a derived slice of EngineState, re-rendering only when the slice changes per `isEqual`. */
export function useEngineSelector<T>(
  engine: EngineLike,
  selector: (state: EngineState) => T,
  isEqual: (a: T, b: T) => boolean = Object.is,
): T {
  const selectorRef = useRef(selector)
  const isEqualRef = useRef(isEqual)
  selectorRef.current = selector
  isEqualRef.current = isEqual

  const cacheRef = useRef<{ has: boolean; state: EngineState | undefined; value: T }>({
    has: false,
    state: undefined,
    value: undefined as T,
  })

  const getSnapshot = () => {
    const nextState = engine.getState()
    const cache = cacheRef.current
    if (cache.has && cache.state === nextState) return cache.value
    const nextValue = selectorRef.current(nextState)
    if (cache.has && isEqualRef.current(cache.value, nextValue)) {
      cache.state = nextState
      return cache.value
    }
    cache.has = true
    cache.state = nextState
    cache.value = nextValue
    return nextValue
  }

  return useSyncExternalStore(engine.subscribe, getSnapshot, getSnapshot)
}
