// 環境ごとの Firestore データベースの選び方（apps/functions/src/lib/firestore.ts）のテスト
import { afterEach, describe, expect, it, vi } from 'vitest'

const { requested } = vi.hoisted(() => ({
  requested: { databaseIds: [] as Array<string | undefined> },
}))

vi.mock('firebase-admin/firestore', () => ({
  getFirestore: (databaseId?: string) => {
    requested.databaseIds.push(databaseId)
    return { databaseId }
  },
}))

import { firestoreDatabaseId, getDb } from '../src/lib/firestore'

afterEach(() => {
  vi.unstubAllEnvs()
  requested.databaseIds = []
})

describe('firestoreDatabaseId', () => {
  it('FIRESTORE_DATABASE_ID が無ければ (default) を使う', () => {
    vi.stubEnv('FIRESTORE_DATABASE_ID', '')
    vi.stubEnv('FUNCTIONS_EMULATOR', '')

    expect(firestoreDatabaseId()).toBe('(default)')
  })

  it('FIRESTORE_DATABASE_ID があればそのデータベースを使う', () => {
    vi.stubEnv('FIRESTORE_DATABASE_ID', 'staging')
    vi.stubEnv('FUNCTIONS_EMULATOR', '')

    expect(firestoreDatabaseId()).toBe('staging')
  })

  it('エミュレーターでは (default) を使う（ルールが (default) にしか読み込まれないため）', () => {
    vi.stubEnv('FIRESTORE_DATABASE_ID', 'staging')
    vi.stubEnv('FUNCTIONS_EMULATOR', 'true')

    expect(firestoreDatabaseId()).toBe('(default)')
  })
})

describe('getDb', () => {
  it('この環境のデータベースを getFirestore に渡す', () => {
    vi.stubEnv('FIRESTORE_DATABASE_ID', 'develop')
    vi.stubEnv('FUNCTIONS_EMULATOR', '')

    getDb()

    expect(requested.databaseIds).toEqual(['develop'])
  })
})
