import type { CapacitorConfig } from '@capacitor/cli';

// ---------------------------------------------------------------------------
// 青学生のミカタ — Capacitor native wrapper (iOS / Android)
// Adapted from sophia-no-mikata/native/capacitor.config.ts (2026-12-06).
//
// appId `com.aoyama.mikata` — CONFIRMED by the user 2026-12-07 02:05 JST.
// The Sign in with Apple Services ID com.aoyama.mikata.service already
// exists in that shape (same shape as Sophia's com.yotuya.mikata).
// App ID creation in Hyuhyu's Apple Developer account uses this ID.
// A bundle ID cannot be changed after store submission.
// ---------------------------------------------------------------------------
const config: CapacitorConfig = {
  appId: 'com.aoyama.mikata',
  appName: '青学生のミカタ',
  webDir: 'www',
  // 起動時に WKWebView の素の背景（黒／白）が見えないよう、
  // LaunchScreen・アプリ内スプラッシュと同じテーマ色で塗る（master29）。
  backgroundColor: '#194530',
  plugins: {
    // Native sign-in (same pattern as Sophia 2026-12-04): the plugin only
    // fetches the provider credential natively; the app finishes sign-in
    // with the Firebase JS SDK (signInWithCredential) so web and native
    // share one auth state. master5 already contains the native login stack
    // (initializeAuth + browserLocalPersistence + native Google/Apple path).
    // CapacitorHttp は有効化しない (master31: enabled:true を撤去 = ログイン修正)。
    // enabled:true は native-bridge の fetch / XMLHttpRequest 全体差し替え
    // (グローバルパッチ) を ON にし、Firebase JS SDK の signInWithCredential
    // (identitytoolkit への POST) を壊す (駒澤 build 11 / 青山 build 24 で実証)。
    // iCal 取得はプラグイン API (Capacitor.Plugins.CapacitorHttp.get) を直接
    // 呼ぶためパッチは不要で、CAPHttpPlugin は enabled 設定に関係なく
    // メソッドを登録する (@capacitor/ios 8.6.3 ソースで確認済み)。
    // master43: ネイティブ起動絵を保持し、Web スプラッシュ絵が描画された
    // 後で JS 側（index.html の master43-nogreen）が hide() する。
    // 従来はネイティブ絵→WebView 素地 #194530（真っ緑）→Web 絵→時間割
    // という緑の区間が見えていた。認証とは無関係。
    SplashScreen: {
      launchAutoHide: false,
      backgroundColor: '#194530',
      showSpinner: false,
    },
    FirebaseAuthentication: {
      skipNativeAuth: true,
      providers: ['google.com', 'apple.com'],
    },
  },
};

export default config;
