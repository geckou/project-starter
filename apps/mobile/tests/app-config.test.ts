import { describe, expect, it } from 'vitest'

import { readFileSync } from 'fs'
import { join } from 'path'

import { googleServicesFile, sentryPlugins } from '../app.config'

const completeEnv = {
  SENTRY_AUTH_TOKEN: 'token',
  SENTRY_ORG: 'example-org',
  SENTRY_PROJECT: 'example-mobile',
}

describe('sentryPlugins', () => {
  it('3 つの変数が揃っていればプラグインを入れる', () => {
    expect(sentryPlugins(completeEnv, true)).toEqual([
      [
        '@sentry/react-native/expo',
        { organization: 'example-org', project: 'example-mobile' },
      ],
    ])
  })

  it.each(['SENTRY_AUTH_TOKEN', 'SENTRY_ORG', 'SENTRY_PROJECT'])(
    '%s が欠けていれば入れない',
    (missing) => {
      expect(
        sentryPlugins({ ...completeEnv, [missing]: undefined }, true)
      ).toEqual([])
      // EAS の変数は空文字で届くこともある
      expect(sentryPlugins({ ...completeEnv, [missing]: '' }, true)).toEqual([])
    }
  )

  it('トークンを props に入れない', () => {
    expect(JSON.stringify(sentryPlugins(completeEnv, true))).not.toContain(
      'token'
    )
  })

  it('パッケージが未インストールなら、変数が揃っていても入れない', () => {
    expect(sentryPlugins(completeEnv, false)).toEqual([])
  })
})

describe('googleServicesFile', () => {
  const none = () => false
  const local = (file: string) => file === './google-services.json'

  it('EAS の File 変数 GOOGLE_SERVICES_JSON があればそのパスを使う', () => {
    expect(
      googleServicesFile({ GOOGLE_SERVICES_JSON: '/tmp/eas/gs.json' }, local)
    ).toBe('/tmp/eas/gs.json')
  })

  it('変数が無ければ手元の google-services.json を使う', () => {
    expect(googleServicesFile({}, local)).toBe('./google-services.json')
    // EAS の変数は空文字で届くこともある
    expect(googleServicesFile({ GOOGLE_SERVICES_JSON: '' }, local)).toBe(
      './google-services.json'
    )
  })

  it('どちらも無ければ設定しない（無いファイルを指すと prebuild が落ちる）', () => {
    expect(googleServicesFile({}, none)).toBeUndefined()
  })
})

// EAS のビルドは apps/mobile を起点に動き、turbo の ^build を通らない。
// @geckou/shared は dist を指す exports で解決されるので、ビルドしないと
// バンドルが「モジュールが見つからない」で落ちる
describe('EAS のビルド設定', () => {
  const root = join(__dirname, '..')
  const readJson = (file: string) =>
    JSON.parse(readFileSync(join(root, file), 'utf8'))

  it('インストール後に依存ワークスペースをビルドする', () => {
    const script: string =
      readJson('package.json').scripts['eas-build-post-install']

    expect(script).toContain('turbo run build')
    expect(script).toContain(`--filter=${readJson('package.json').name}^...`)
  })

  it('各プロファイルが EAS の環境（Environment Variables の組）を指定する', () => {
    const profiles = readJson('eas.json').build

    expect(profiles.development.environment).toBe('development')
    expect(profiles.preview.environment).toBe('preview')
    expect(profiles.production.environment).toBe('production')
  })
})
