// Japanese strings of Genmai's own UI texts (not part of Mozc): texts the redesigned windows add or word
// differently from Mozc's Qt dialogs. `tr` looks here before Mozc's translations (GUIStrings.swift), so an
// entry also replaces a Mozc translation for the same English source. Key: context, then English source.

let kGenmaiJapaneseTranslations: [String: [String: String]] = [
  "Settings": [
    "[ProductName] Settings": "[ProductName] 設定",
    // Panes
    "General": "一般",
    "Input": "入力",
    "Conversion": "変換",
    "Suggestions": "サジェスト",
    "AI": "AI",
    "Privacy": "プライバシー",
    "Updates": "アップデート",
    "How you type, key bindings and the characters [ProductName] enters.":
      "入力方式、キー操作、入力する文字の種類を設定します。",
    "Switching while you type, and fullwidth and halfwidth characters.": "入力中の切り替えと、全角・半角の扱いを設定します。",
    "Learning, dictionaries and special conversions.": "学習、辞書、特殊な変換を設定します。",
    "The candidates shown while you type.": "入力中に表示する候補を設定します。",
    "Conversion with the language model on this Mac.": "この Mac の中の言語モデルによる変換を設定します。",
    "Check network permissions and manage learning.": "通信権限の確認と学習の設定ができます。",
    "Input method network permissions": "IME本体のネットワーク権限",
    "Checking signature and permissions…": "署名と権限を確認中…",
    "Could not verify input method permissions.": "IME本体の権限を確認できませんでした。",
    "The input method signature failed validation.": "IME本体の署名を検証できませんでした。",
    "App Sandbox is off. Network access is unrestricted by App Sandbox.":
      "App Sandboxが無効です。サンドボックスによる通信制限はありません。",
    "Signature verified · App Sandbox enabled": "署名を検証済み・App Sandboxは有効です",
    "Outgoing connections": "外部への接続",
    "Incoming connections": "外部からの接続",
    "Allowed": "許可",
    "Blocked": "禁止",
    "Check again": "再確認",
    "Checks the input method on disk. The separate settings app downloads AI models and checks for app updates.":
      "ディスク上のIME本体の署名と権限を確認します。AIモデルの取得や本体の更新確認は、別の設定アプリが行います。",
    "Keep [ProductName] up to date.": "[ProductName] を最新の状態に保ちます。",
    // General
    "Typing": "入力",
    "Input method": "入力方式",
    "Romaji input": "ローマ字入力",
    "Kana input": "かな入力",
    "Key bindings": "キー操作",
    "Customize…": "カスタマイズ…",
    "Romaji table": "ローマ字テーブル",
    "The custom key bindings are empty. Customize them, or choose another style; until then the settings are not saved.":
      "カスタムのキー操作が空です。カスタマイズするか、別の設定を選んでください。それまで設定は保存されません。",
    "Characters": "文字",
    "Punctuation": "句読点",
    "Symbols": "記号",
    "Space": "スペース",
    "Numeric keypad": "テンキー",
    "¥ key": "¥ キー",
    "Candidates": "候補",
    "Selection shortcut": "候補を選ぶショートカット",
    "None": "なし",
    "1–9": "1〜9",
    "A–L": "A〜L",
    "Reset": "リセット",
    "Reset All Settings…": "すべての設定を初期値に戻す…",
    "Personalization data and input history are kept.": "学習データと入力履歴は残ります。",
    "Uninstall": "アンインストール",
    "Run this command in Terminal to update [ProductName], then log out of macOS and log back in.":
      "[ProductName] を更新するには、ターミナルで次のコマンドを実行し、macOS からログアウトして再度ログインしてください。",
    "Run this command in Terminal to remove [ProductName], then log out of macOS and log back in.":
      "[ProductName] を削除するには、ターミナルで次のコマンドを実行し、macOS からログアウトして再度ログインしてください。",
    "Copy": "コピー",
    "Copied": "コピー済み",
    "Copy failed": "コピー失敗",
    "Uninstall [ProductName]…": "[ProductName] をアンインストール…",
    "Removes [ProductName]. You choose whether your dictionary, learning data and settings go too.":
      "[ProductName] を削除します。辞書・学習データ・設定も削除するかは選べます。",
    "Do you want to reset all settings to their defaults? Personalization data and input history are kept.":
      "すべての設定を初期値に戻しますか？学習データと入力履歴は残ります。",
    // Input
    "Input modes": "使用する入力モード",
    "Hiragana": "ひらがな",
    "Katakana": "カタカナ",
    "Half-width Katakana": "半角カナ",
    "Full-width Alphanumeric": "全角英数",
    "Alphanumeric": "英数",
    "Choose which modes appear in the input menu. Keep at least one mode on.":
      "入力メニューに表示するモードを選びます。少なくとも1つはオンにしてください。",
    "Add Genmai under System Settings → Keyboard → Input Sources → Japanese.":
      "システム設定の「キーボード」→「入力ソース」で「日本語」から Genmai を追加してください。",
    "macOS did not apply the change. Check Input Sources in System Settings.":
      "変更が反映されませんでした。システム設定の「キーボード」→「入力ソース」を確認してください。",
    "Input assistance": "入力補助",
    "Switch to halfwidth automatically": "自動で半角英数に切り替える",
    "Switches to halfwidth alphanumerics when the input looks like English, a URL or a number.":
      "英単語、URL、数字のような入力を自動で半角英数にします。",
    "Shift key switches to": "Shift キーで切り替える入力",
    "Convert at punctuation": "句読点で自動変換する",
    "Always use the Japanese keyboard layout": "日本語入力では常に日本語キー配列を使う",
    "Fullwidth and halfwidth": "全角と半角",
    // Conversion
    "Learning": "学習",
    "Learn from what you type": "入力内容から学習する",
    "Yes": "する",
    "Yes, without recording new data": "する（新しく記録しない）",
    "No": "しない",
    "Clear Personalization Data…": "学習データを消去…",
    "Dictionaries": "辞書",
    "User dictionary": "ユーザー辞書",
    "Edit…": "編集…",
    "Homonym dictionary": "同音異義語辞書",
    "Shows how words with the same reading differ, next to the candidates.":
      "同じ読みの言葉の使い分けを候補の横に表示します。",
    "Special conversions": "特殊変換",
    "Single kanji": "単漢字",
    "Symbols and arrows": "記号",
    "Emoticons": "顔文字",
    "Katakana to English": "カタカナ英語",
    "Postal codes": "郵便番号",
    "Spelling correction": "「もしかして」変換",
    "Calculator": "計算機",
    "Special numbers": "特殊数字",
    "Date and time": "日付と時刻",
    "Emoji": "絵文字",
    // Suggestions
    "Sources": "候補のもと",
    "Input history": "入力履歴",
    "System dictionary": "システム辞書",
    "Realtime conversion": "リアルタイム変換",
    "Shows the conversion of the whole input as the first suggestion.": "入力全体の変換結果を最初の候補に表示します。",
    "Display": "表示",
    "Maximum number of suggestions": "サジェストの最大数",
    // Privacy
    "Secret mode": "シークレットモード",
    "Temporarily stops learning, history-based suggestions and the user dictionary.":
      "学習、入力履歴からのサジェスト、ユーザー辞書を一時的に止めます。",
    "Presentation mode": "プレゼンテーションモード",
    "Temporarily hides all suggestions.": "すべてのサジェストを一時的に表示しません。",
    // Updates
    "Logging level (debug builds)": "ログレベル（デバッグビルド）",
    "Logging": "ログ",
  ],
  "About": [
    "About [ProductName]": "[ProductName] について",
    "Version %@": "バージョン %@",
    "Japanese input with on-device AI conversion": "端末内の AI で変換する日本語入力",
    "Website": "Web サイト",
    "Report an Issue": "問題を報告",
    "Acknowledgments": "謝辞",
  ],
]
