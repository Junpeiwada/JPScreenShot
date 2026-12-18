import AppKit
import ImageIO
import ScreenCaptureKit

// キャプチャ → OCR → 結果表示 の全体制御。
//
// 実装計画 4.1 の流れをここに集約する。段階 1 の時点ではメニューバー常駐まで
// を担い、キャプチャ以降は段階 2/3 で実装する。
@MainActor
final class AppCoordinator {
    private let menuBar = MenuBarController()
    private let settings = Settings.shared
    private var preloadedContent: SCShareableContent?
    /// 選択中はビューの weak 参照に加えて本体を保持する。
    private var selection: SelectionCoordinator?
    private var capturing = false
    /// 結果ウィンドウ。閉じたら nil にして画像を解放する。
    private var resultWindow: ResultWindow?
    /// 設定ウィンドウ。開いている間だけ保持する。
    private var settingsWindow: SettingsWindow?
    /// アプリ内自動更新。生成時点で定期確認が動き出すため保持し続ける。
    private let updater = UpdaterController()
    /// アプリのアクティブ状態の監視（ウィンドウレベルの連動用）。
    ///
    /// AppCoordinator はアプリの生存期間ずっと保持されるため解除はしない。
    /// Swift 6 の nonisolated な deinit からは MainActor 隔離のこの配列に
    /// 触れられないので、解除するなら別の作りが必要になる。
    private var activationObservers: [NSObjectProtocol] = []

    init() {
        menuBar.onCapture = { [weak self] in self?.beginCapture() }
        menuBar.onShortcut = { [weak self] in self?.beginCapture(freeze: true) }
        menuBar.currentMode = { [weak self] in
            self?.settings.recognitionMode ?? .japanese
        }
        menuBar.onSelectMode = { [weak self] mode in
            self?.settings.recognitionMode = mode
            // 結果ウィンドウが開いていれば、そちらも即座に再認識する（6.3）。
            self?.resultWindow?.applyMode(mode)
        }
        menuBar.onOpenSettings = { [weak self] in
            self?.openSettings()
        }
        menuBar.onShowAbout = { [weak self] in
            self?.showAbout()
        }
        menuBar.onCheckForUpdates = { [weak self] in
            self?.updater.checkForUpdates()
        }
        menuBar.onShowResultWindow = { [weak self] in
            self?.resultWindow?.bringToFront()
        }
        menuBar.hasResultWindow = { [weak self] in
            self?.resultWindow?.canBringToFront ?? false
        }

        observeActivation()
    }

    // MARK: - ウィンドウレベル

    /// アプリのアクティブ状態にウィンドウレベルを連動させる。
    ///
    /// アクティブな間は .floating で手前に、他アプリへ移ったら .normal に
    /// 落として普通に背面へ回れるようにする。LSUIElement アプリは Dock
    /// アイコンが無いため、撮影直後に手前へ出せることが重要な一方、作業中
    /// ずっと居座られると邪魔になる。その両立をここで一手に引き受ける。
    ///
    /// ウィンドウ側の becomeKey / resignKey では判定できない。resignKey は
    /// アプリ内の別ウィンドウやモーダル（NSAlert・NSOpenPanel）が出ただけで
    /// 発火するため、設定を開いたりエラーを表示するたびに沈んでしまう。
    /// アプリ単位で見れば、そうした場面では isActive のまま変わらない。
    private func observeActivation() {
        let center = NotificationCenter.default
        let names: [(Notification.Name, Bool)] = [
            (NSApplication.didBecomeActiveNotification, true),
            (NSApplication.didResignActiveNotification, false),
        ]
        for (name, floating) in names {
            let observer = center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.setWindowsFloating(floating)
                }
            }
            activationObservers.append(observer)
        }
    }

    /// 開いている全ウィンドウのレベルを揃える。
    ///
    /// 結果ウィンドウと設定ウィンドウは必ず同レベルに保つ。レベルが
    /// 食い違うと、低いほうが常にもう一方の背面に描画されて操作できなくなる
    /// （どちらも center() で開くため、まず確実に重なる）。
    private func setWindowsFloating(_ floating: Bool) {
        resultWindow?.setFloating(floating)
        settingsWindow?.setFloating(floating)
    }

    // MARK: - キャプチャ

    private func beginCapture(freeze: Bool = false) {
        guard !capturing else { return }
        capturing = true
        Task { @MainActor in
            defer { capturing = false }
            guard ScreenPermission.ensure() else { return }
            resultWindow?.hideForCapture()
            do {
                let coordinator = SelectionCoordinator()
                selection = coordinator
                defer { selection = nil; preloadedContent = nil }
                // アイコンからは即座に選択を開始。ショートカットでは先にメニューごと撮る。
                let preload = Task { @MainActor in
                    guard !freeze else { return }
                    let content = try? await ScreenCaptureService.fetchShareableContent()
                    guard !Task.isCancelled else { return }
                    self.preloadedContent = content
                    coordinator.updateShareableContent(content)
                }
                defer { preload.cancel() }
                let snapshots: [CGDirectDisplayID: ScreenCaptureService.Snapshot]
                if freeze {
                    let content = try await ScreenCaptureService.fetchShareableContent()
                    preloadedContent = content
                    snapshots = try await ScreenCaptureService.freeze(content: content)
                } else {
                    snapshots = [:]
                }
                // SCWindow は非 Sendable なので対象は MainActor に残し、完了だけを通知する。
                var target: CaptureTarget?
                await withCheckedContinuation { continuation in
                    coordinator.begin(content: preloadedContent, snapshots: snapshots) {
                        target = $0
                        continuation.resume()
                    }
                }
                let capture: CaptureResult
                switch target {
                case .region(let rect):
                    if freeze {
                        guard let screen = ScreenGeometry.screen(containing: rect),
                              let id = ScreenGeometry.displayID(of: screen),
                              let shot = snapshots[id] else { throw CaptureError.noDisplayFound }
                        capture = try await shot.crop(rect)
                    } else {
                        await preload.value
                        capture = try await ScreenCaptureService.capture(
                            appKitRect: rect, content: preloadedContent)
                    }
                case .window(let window):
                    capture = try await ScreenCaptureService.capture(
                        window: window, includeShadow: settings.includeWindowShadow)
                case nil:
                    resultWindow?.restoreAfterCapture()
                    return
                }
                showResult(capture)
            } catch {
                presentError(error)
                resultWindow?.restoreAfterCapture()
            }
        }
    }

    /// 結果ウィンドウを表示する（要求 4.3）。
    ///
    /// 一時ファイルに書き出してプレビュー.app で開く方式はやめた。
    /// プレビューはウィンドウに合わせて画像を拡大するため 1x の
    /// スクリーンショットがぼやけて見え、要求 4.3 の「等倍より大きく
    /// 拡大はしない」に反する。自前のウィンドウなら等倍で出せる。
    private func showResult(_ capture: CaptureResult) {
        // 前のウィンドウを必ず閉じてから開く。
        //
        // NSWindow.delegate は weak なので、resultWindow を上書きすると
        // ResultWindow を強参照する者がいなくなって即座に解放される。
        // すると windowWillClose が呼ばれず、ユーザーが 1 枚目を閉じても
        // CGImage が解放されないままウィンドウだけ画面に残る
        // （isReleasedWhenClosed = false のため NSWindow も残る）。
        resultWindow?.close()
        resultWindow = nil

        let window = ResultWindow()
        resultWindow = window
        window.onClose = { [weak self, weak window] in
            // 画像を解放するため参照を切る（非機能要求・メモリ）。
            // 別のウィンドウに差し替わっている場合は消さない。
            guard let self, self.resultWindow === window else { return }
            self.resultWindow = nil
        }
        window.onNewCapture = { [weak self] in
            self?.beginCapture()
        }
        window.show(capture: capture)
    }

    /// 開いている結果ウィンドウの注釈スタイルを保存する（終了時）。
    func flushAnnotationStyles() {
        resultWindow?.flushAnnotationStyles()
    }

    #if DEBUG
    /// Debug ビルド限定。起動引数 `-JPSOpenImage <画像のパス（PNG／ゲインマップ付き HEIC・JPEG）>`（任意で
    /// `-JPSOpenImageScale <倍率>`、既定 2）があれば、その画像で結果ウィンドウを開く。
    /// 画面収録の権限なしで見た目を確認するためのもの。UserDefaults の引数ドメインで
    /// 読むので `defaults` への書き込みは起きない。リリースビルドには入らない。
    func openDebugImageIfRequested() {
        let defaults = UserDefaults.standard
        guard let path = defaults.string(forKey: "JPSOpenImage"), !path.isEmpty else { return }
        let scale = defaults.object(forKey: "JPSOpenImageScale") != nil
            ? CGFloat(defaults.double(forKey: "JPSOpenImageScale")) : 2
        // ゲインマップ付き HEIC/JPEG なら HDR 版も渡す（無ければ hdrImage = nil）。
        guard let loaded = GainMapImageLoader.load(url: URL(fileURLWithPath: path)) else {
            NSLog("JPSOpenImage: 画像を読めませんでした: %@", path)
            return
        }
        showResult(CaptureResult(
            image: loaded.sdr, scale: scale > 0 ? scale : 2, hdrImage: loaded.hdr))
    }
    #endif

    private func presentError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "キャプチャできませんでした"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    // MARK: - その他のメニュー項目

    /// 設定を開く。
    ///
    /// ステータスメニューだけでなく、メインメニューの ⌘, からも呼ばれるため
    /// private にはできない（AppDelegate 経由で到達する）。
    func openSettings() {
        let window = settingsWindow ?? SettingsWindow()
        settingsWindow = window
        window.onClose = { [weak self] in
            self?.settingsWindow = nil
        }
        window.show()
    }

    private func showAbout() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"

        let alert = NSAlert()
        alert.messageText = "JPScreenShot \(version) (\(build))"
        alert.informativeText = """
            画面の範囲をキャプチャし、画像と OCR テキストの
            どちらでもコピーできるようにするアプリです。

            使い方:
            ・メニューバーのアイコンをクリックすると選択が始まります
            ・ドラッグで範囲をキャプチャ
            ・ウィンドウをクリックするとそのウィンドウをキャプチャ
            ・結果ウィンドウの「テキストを認識」で OCR を実行
            ・結果ウィンドウの「新規キャプチャ」で続けて撮影
            ・右クリックでメニュー（認識モードの切替・設定）
            ・Esc で選択をキャンセルできます

            プライバシー:
            OCR は Vision framework によるオンデバイス処理です。
            画像もテキストも外部に送信しません。キャプチャ画像は
            「保存」を押したときだけディスクに書き込まれます。
            """
        alert.alertStyle = .informational
        alert.runModal()
    }
}
