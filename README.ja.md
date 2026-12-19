<p align="right"><a href="README.md">English</a> · <a href="README.zh-TW.md">繁體中文</a> · <a href="README.zh-CN.md">简体中文</a> · <b>日本語</b> · <a href="README.ko.md">한국어</a></p>

<p align="center"><img src="assets/cover.png" width="100%" alt="画面右端の Tally。デモのセッション 9 件のうち 1 件が返信待ちです。"></p>

<p align="center">返信を待つプロジェクトも、Claude と Codex の残りの利用枠も、画面の端にカーソルを合わせるだけで確認できます。</p>

<p align="center">
  <a href="https://github.com/jettoai/tally/releases/latest/download/Tally.dmg"><img src="assets/download-macos-ja.svg" alt="macOS 版をダウンロード" width="280"></a>
  <br><sub>無料 · macOS 14 以降 · <a href="#インストール">そのほかのインストール方法</a> · <a href="#headless">Rust CLI</a> · <a href="#agent">エージェントでインストール</a> · <a href="https://github.com/jettoai/tally/releases">リリースノート</a></sub>
</p>

## プロジェクトごとに、返信待ちを先頭に

バーを画面の上端や下端にドラッグすると横並びに、左右の端では縦並びになります。リングにカーソルを合わせるとアカウントごとの残量を確認できます。ターミナルアイコンに合わせると Claude と Codex の状態が並び、クリックで会話に戻れます。

<p align="center">
  <img src="assets/readme/accounts.png" width="960" alt="デモデータによる 4 通りの配置。左上は上端から下へ、右上は下端から上へ、下段は左右の端から内側へ開きます。">
</p>

<details>
<summary>使用量パネルの全体を見る（デモデータ）</summary>

<p align="center">
  <img src="assets/readme/usage.png" width="452" alt="使用量パネルの全体を見る（デモデータ）">
</p>

</details>

## アカウントは手動でも自動でも

手動でアカウントを指定するか、利用枠の残量とリセット時刻に応じて自動で選べます。Tally は公式 CLI でご自身の有料サブスクリプションの使用量を読み取ります。

```sh
ty claude
ty codex
```

<a id="headless"></a>

## アプリを開かずに Rust CLI を使う

Mac に [Tally](#cli-setup) をインストールすると、メニューバーアプリを起動せずに、ターミナルから管理対象のセッション一覧を取得したり、エージェント連携やローカルフックの設定を確認したりできます。

```sh
ty ls --json
ty doctor --json
ty hooks check
```

スクリプトでは `ty ls --json` が返す `windows` 配列を利用できます。`ty --skill` で Claude Code と Codex 向けのコマンドガイドを表示できます。

Rust CLI は macOS 版の Tally.app に同梱されています。利用枠の更新やアカウントの自動選択には、アプリをバックグラウンドで実行してください。

## ワークフローをカスタマイズ

13 セッションで 1 つの Claude アカウントを共有していても、残量が 10% になったら自分のスクリプトで 1 回だけ通知。各セッションにメッセージは届きません。

スクリプトを作成したら、次の内容で `~/.tally/hooks.json` を作成します。ファイルがすでにある場合は、このオブジェクトを `hooks` 配列に追加します。 [設定手順とサンプルスクリプト](docs/local-hooks.md)

```json
{"hooks":[{"on":"account.low","provider":"claude","run":"~/.tally/hooks/notify"}]}
```

```sh
ty hooks check
ty hooks test account.low
ty warning --threshold 10 --messages off
```

プレビューでは実行されません。信頼できるスクリプトだけを `--run` でテストしてください。

### 連携方法の一覧

| やりたいこと | 使うもの | 最初に読む |
|---|---|---|
| セッションの待機時や残り枠が少ないときに自分のスクリプトを実行する | `~/.tally/hooks.json` | [ローカル Hook](docs/local-hooks.md) |
| 署名付きイベントを自分の URL に送る | `ty events sink set <url> --secret-stdin` | [待機イベント](docs/session-wait-events.md) |
| スクリプトから残り枠とセッションを読む | `ty status --json`、`ty ls --json`、`ty cost --json` | [状態フィールド](docs/status-state-observation.md) |
| 自分のチェックで起動を止める | `ty prespawn set '<command>'` | `ty help prespawn` |
| 新しい worktree をすべて準備する | リポジトリ内の `.tally/worktree-setup.sh` | `ty help worktree` |
| エージェントに Tally を使わせる | `ty --skill`、`/tally` コマンド、MCP ツール | [Harness ガイド](docs/harness.md) |

### ウインドウを個別に操作

アドレスは `ty ls` で確認できます。`ty msg t7 "Ready?" --dry-run` で送信をプレビューし、`ty restart t7` で Claude の再起動を、`ty switch t7 work` でアカウント変更を要求します。`t7` と `work` は自分のアドレスとアカウントに置き換えてください。`queued` は実行待ちです。

## インストール

DMG を開き、**Tally.app** を「アプリケーション」にドラッグして起動します。**設定 → 連携** で CLI やエージェントツールを選んでインストールできます。 [そのほかのインストール方法](#インストール方法)

**Tally の標準コマンドは `ty` です。** 名前が空いていれば互換用の `tally` も作成します。v0.85.151 より前のバージョンには `tally` のみが含まれます。

<a id="agent"></a>

### Claude Code または Codex に貼り付ける

```text
この Mac に Tally とエージェント連携をインストールしてください。既存のアプリ、ty、tally は上書きしないでください。
未導入の場合は https://github.com/jettoai/tally/releases/latest/download/Tally.dmg のみを使い、
macOS Gatekeeper と開発元 Jetto AI, LLC（87Z993GX39）を確認してから /Applications に入れてください。
検証失敗や名前の競合、権限の要求があれば中止して知らせてください。
/Applications/Tally.app/Contents/Helpers/ty があれば、そのパスで install --dry-run --json、
install --json、doctor --json を順に実行してください。なければバージョンを報告し、連携はスキップしてください。
アプリ、ショートカット、連携の結果を別々に報告してください。サインインとフック承認は自分で行います。
```

<a id="cli-setup"></a>

### 新版アプリをターミナルから設定する

設定画面を開かずに CLI ショートカットと Claude Code、Codex の連携を導入できます。`ty` 同梱版が必要です。

```sh
/Applications/Tally.app/Contents/Helpers/ty install
```

同じパスで `doctor --json` を実行して確認します。PATH 設定後は `ty --skill` でエージェント向けガイドを読めます。Codex で `/hooks` を確認し、新しいセッションを開始してください。

## トークンの行き先を見る

Tally は Mac 上の会話ログから、プロジェクトごとにトークン数と定価ベースの費用を集計します。初回はアプリを起動してレポートを作成してください。アプリ終了後も `ty cost --json` で最後に保存されたレポートを取得できます。

<p align="center">
  <img src="assets/readme/tokens.png" width="452" alt="Tally · トークンの行き先を見る · tokens">
</p>

<details>
<summary>支出ページ</summary>

支出ページ（タブを開いたときに最初に出るページ）は、そのトークンを金額に換算します：プロジェクトごとの Claude の使用量を Anthropic の定価で計算し、合計を入力、キャッシュ書込、キャッシュ読込、出力に分けて示します。Codex のトークンも集計しますが、Tally が信頼できる価格表がないため金額には換算しません。`ty cost --json` を使えば、同じ数字をスクリプトから受け取れます。

<p align="center">
  <img src="assets/readme/spend.png" width="452" alt="Tally · トークンの行き先を見る · spend">
</p>

</details>

## 読み取り専用、あなた自身の有料サブスクリプションで

- 使用量は公式の `claude` と `codex` CLI（`claude -p "/usage"` と `codex app-server`）を通じて読み取るので、渡すべきセッションキーやブラウザの Cookie はありません。
- Tally はアクセスのプロキシ、共有、転売を一切行わず、トークンをログに残すことも送信することもありません。
- Electron を使わない単一のネイティブ Swift アプリで、会話ログを読み取るコアは Rust で書かれています。

<details>
<summary>仕組み（そして決してしないこと）：すべての読み取りと、名前を挙げた少数の書き込み</summary>

- **公式 CLI 経由で使用量を取得。** 使用量は各プロバイダの**公式 CLI**
  （`claude -p "/usage"` と `codex app-server`）を通じて読み取ります。公式クライアントが
  プロバイダとの認証と認証情報の管理を担い、アカウント検出ではログインの属性を確認します。
- **読み取り専用、ただし明示された例外が 1 つ。** `claude auth login` は OAuth のやり取りを
  終えるとそこで止まるため、Tally が作成してサインインまで済ませた config home も、
  最初のセッションでは初回起動ウィザード（テーマ選択と、たった今サインインしたばかりの
  アカウントへのサインイン要求）に出会うことになります。そこで Tally 自身が行った
  サインインの後（アカウントの追加、またはカードからの更新）、Claude Code 自身が
  「ウィザードは完了した」と記録するフィールド `hasCompletedOnboarding` を、その home の
  状態ファイルにマージします。Tally が新規作成する home には、既存アカウントですでに
  答えたフォルダ信頼の回答もあらかじめ入れておきます。あくまでマージであって置き換えでは
  なく、解析できないファイルは書き換えずに拒否し、ウィザードを終えた home はバイト単位で
  そのまま残します。資格情報には決して触れず、他の home をスキャンして修復することも
  決してありません。
- **用途が一つだけの、任意の root ヘルパー。** `fseventsd` のようなプロセスが CPU を使い切り続けると、
  Tally は `~/.tally/logs/process-forensics/` に証拠ファイルを残します。root 所有のプロセスの
  `sample` と `fs_usage` を取るには root 権限が必要なので、設定画面（または `ty forensics setup`）から
  ヘルパーを一度だけインストールできます。実行するのはシステム自身のパスワードウインドウで、
  Tally はパスワードを見ません。書き込む root 所有のファイルは
  `/Library/PrivilegedHelperTools/ai.jetto.tally.forensics` と `/etc/sudoers.d/tally-forensics` の 2 つだけです。
  ヘルパーが受け取るのはプロセス番号 1 つで、実行するのはその 2 つの読み取り専用ツールだけです。
  設定するまでは無効で、`ty forensics remove`（または設定画面の「削除」ボタン）で 2 つとも消えます。
- **ポーリングは常にひとつ。** CLI を実行するのはメニューバーアプリだけです（デフォルト
  1 分間隔、2／5／15 分に緩和可能）。`ty` ランチャーはローカルのスナップショット
  （`~/.tally/snapshot.json`：パーセンテージとパスのみ、トークンは決して含まない）を
  読むだけなので、ターミナルを 10 個開いても追加の読み取りはゼロです。
- **自分のアカウントだけ。** マルチアカウントとは、*あなた自身*が支払い、*あなたの*マシン上に
  あるサブスクリプションのことです。Tally はアクセスのプロキシも、共有も、転売も
  しません。アカウント切り替えは、あなたがすでに所有している config ディレクトリで公式 CLI を
  起動するだけです。
- **ローカル中心、エラーレポートは任意で既定オフ。** 使用量の読み取り、下記の匿名の利用状況、
  そして設定で「クラッシュとエラーのレポートを送信」をオンにした場合に Sentry へ送る
  エラーレポート以外、何もマシンの外へ出ません。レポートに含まれるのはスタックトレース、
  アプリと macOS のバージョン、Mac の機種、言語とタイムゾーン、接続から Sentry が推定する
  おおよその地域で、IP アドレス、アカウント、使用量の数値、ファイルの内容は決して含まれません。同じ場所でいつでもオフにできます。
- **匿名の利用状況、既定でオン。** Tally の起動時と、実行中はおよそ 1 日 1 回、ランダムなデバイス ID、
  アプリのバージョン、ビルドの種類を jetto.ai に送り、インストール数と
  利用者数の集計に使います。アカウント、使用量の数値、プロジェクト名、ファイルの内容は送りません。
  通常の Web リクエストと同じく、サーバーには IP アドレスと標準の User-Agent ヘッダーが届きます。
  設定 > 情報 の「匿名の利用状況を送信」をオフにすると、それ以降は何も送信されません。
- **連携のための小さな API。** ダッシュボードやスクリプトは `ty` CLI を通じて Tally と
  やり取りします。接続するソケットやサーバーはありません。
  - `ty status --json` は読み取り側です。各アカウントの残りのウィンドウとリセット時刻に
    加えて `sessions` を返します。これは監督対象のセッション 1 つにつき 1 件で、`pid`、
    `project`、`state`、`model`、`effort`、`taskList`（書き込み先のタスクリスト）を含みます。
    レポートには `"version": 1` が付き、追加のみです。後のバージョンでフィールドが増えることは
    ありますが、既存のフィールドが消えたり意味が変わったりすることはありません。
  - `ty ls` で宛先を確認し、通常のメッセージには `ty msg t7 "Ready?"` を使います。端末に入力して Return を押す場合のみ `ty submit t7 "Ready?"` を使います。

</details>

### 日常 CLI クイックスタート

このバージョンから、初回サインイン時に「AI アシスタント連携を設定」が選択されています。「完了して設定」でガイド、受信トレイ通知と Codex の north-star フックをインストールできます。選択を解除して後で「設定 → 連携」から有効にすることもできます。Codex の `/hooks` で確認し、新しい会話を開始してください。

同じ連携を `ty install`、`ty doctor`、`ty repair`、`ty uninstall` で管理できます。初回は `/Applications/Tally.app/Contents/Helpers/ty install` を実行できます。`--dry-run` で書き込まずに確認できます。個別のプロジェクト設定、アカウントと別途導入したツールは保持されます。アプリも削除する場合は「設定 → 情報 → Tally をアンインストール」を使用してください。直接ゴミ箱に移動するとクリーンアップは実行されません。

`ty uninstall --all` は、Tally がユーザーとプロジェクトのルールに追加した部分も削除します。アプリのアンインストールも同じ処理を行い、インストール記録を確認できない場合は停止します。

アプリは PATH を変更せず、Astral の `ty` を上書きしません。PATH が Tally のショートカットを選ばない場合、リンク先がインストール済み Tally アプリであることを確認して `~/.local/bin/ty` を使えます。既存の `tally` バックエンドコマンドも使えます。任意のソーススクリプト `scripts/install-ty.sh` は Cargo とインストール済みバックエンドが必要で、ショートカットと `tally` 互換エイリアスを自身で管理します。アプリはこの旧インストールを引き継ぎません。

- `ty claude` と `ty cc` は Claude を、`ty codex` と `ty cx` は Codex を起動します。
- `ty ls` はセッション一覧を表示し、`ty read t7` はセッションを読み取ります。
- `ty msg t7 'text' --dry-run` はネイティブメッセージをプレビューします。`ty message app/codex 'text'` はアカウントと thread を検証できる場合に Codex のネイティブキューを使い、Claude 宛てにはネイティブ socket を使います。ネイティブアドレスがなければ停止し、自動で入力には切り替わりません。送信は受信を意味しません。
- `ty submit t7 'text'` は入力して Return を押します。既定でダイアログを拒否します。`--dry-run` はプレビュー、`--json` は JSON 出力です。`--if idle` は `--wait` や `--async` と併用できません。待機には `--timeout SECONDS` を使えます。`--async` は requestId を返し、`ty wait <request-id> [--timeout SECONDS] [--json]` はそのリクエストの証拠のみを報告します。ネイティブメッセージは受信の証拠がなければ unconfirmed です。スラッシュコマンドは Claude のみで、`/clear` には `ty clear` を使います。
- `ty clear t7 --dry-run` はスマートクリアをプレビューします。作業中、サブエージェントの実行中、状態不明の場合は拒否されます。アカウントや provider が切り替わる可能性があるため、実行前に確認します。スクリプトでは `--yes` を使えます。`receiverReady: false` と表示された場合は、先に supervisor を更新してください。既存の session clear、`ty send`、`ty type` も利用できます。
- `ty --help` は日常のコマンドを表示し、`ty help <command>` は 1 つのコマンドの詳細を表示し、`ty help --all` はバックエンドのコマンドを一覧表示します。Zsh で `compinit` の後に `source <(ty completion zsh)` を実行すると、コマンドとセッションの宛先を補完できます。

## 機能

すべての機能を 1 行ずつ並べた地図です。詳しい解説は [docs/features.ja.md](docs/features.ja.md) にあります。

| 場所 | 得られるもの |
|---|---|
| [ダッシュボード](docs/features.ja.md#ダッシュボード) | アカウントプールと予測、使用量アドバイザー、メニューバー表示、ピン留めできるガラスパネル、カードとリストの密度、プロジェクト別のトークン使用量、リセット時刻、ログイン状態、Codex のリセットバンキング |
| [セッションボード](docs/features.ja.md#セッションボード) | 会話ごとに 1 枚のカード、ブロック状態、赤い点、セッションごとの CPU とメモリ |
| [起動コントロールプレーン](docs/features.ja.md#起動コントロールプレーン) | スマート選択、上限ハンドオフ、`/clear` での引っ越し、早めのスタート、`ty type`、worktree、リロード、そして `ty` CLI（`ty status --json` を含む）、status line、Claude Code スキル、シェルシム、Harness ツール |
| [見た目と作り](docs/features.ja.md#見た目と作り) | 6 つのアプリ言語、ネイティブ Swift、サードパーティ依存は 1 つだけ |

## FAQ

<details>
<summary>macOS のメニューバーで、複数の Claude Max アカウントの使用上限を見るには？</summary>

各アカウントを、それぞれ別の設定ディレクトリで Claude Code にサインインさせます（例：
`CLAUDE_CONFIG_DIR=~/.claude2 claude` を実行してログイン）。Tally は `~/.claude*` のログインと
Codex のインストールをすべて見つけ、各アカウントの 5 時間・週間・フラッグシップモデルのウィンドウを
1 行ずつ表示し、プロバイダごとのアカウントを 1 つの予算にまとめてメニューバーに出します。

</details>

<details>
<summary>Tally はプロキシ、またはアカウント共有ツールですか？</summary>

いいえ。Tally は Claude Code と Anthropic の間に入らず、アクセスのプロキシ、共有、転売も行いません。
各アカウントの使用量は公式 CLI 経由で読み取り、`ty claude` は最も余裕のあるアカウントの設定
ディレクトリで公式 CLI を起動します。どのアカウントも、あなた自身の Mac 上の、あなた自身の
有料サブスクリプションです。

</details>

<details>
<summary>Tally は ccusage や他の使用量トラッカーと何が違うの？</summary>

[ccusage](https://github.com/ryoppippi/ccusage) のようなツールはターミナル CLI で、ローカル
ログからトークン支出を推定します。Tally はネイティブのメニューバーアプリで、ベンダーが実際に
適用するクォータウィンドウ（5 時間、週間、フラッグシップモデル）をすべての Claude / Codex
アカウントについて同時に表示し、その数字に基づいて動くランチャーも備えています。トークンビューは「どれだけ使ったのか、何に使ったのか」
という問いにも、プロジェクト単位で、ローカルのトランスクリプトから直接答えます。金額の推測は
しません。そしてセッションボードは、ccusage や他の使用量メーターよりも一段深く踏み込みます。動いているセッションが
1 枚ずつカードになり、どれがあなたを待って止まっているのか、それぞれがマシンにどれだけ負担を
かけているのかが、メモリを抱えているプロセスまで分かります。読み取り専用で、自分で契約した
有料サブスクリプションのみが対象です。

</details>

<details>
<summary>Tally は CodexBar、Claude Usage Tracker、Usage4Claude と何が違いますか？</summary>

2026 年 10 月時点で、これらはいずれもネイティブのメニューバーメーターで、複数アカウントに対応した
ものもあります。Tally が加えているのは次の点です。使用量は公式の `claude` と `codex` CLI だけを通して
読み取るので、セッションキーやブラウザの Cookie を渡す必要がありません。プロバイダごとのアカウントを
1 つの予算にまとめ、今のペースでいつ尽きるかを予測します。そして `ty claude` は、残りクォータと
リセット時刻から新しいセッションのアカウントを選び、あるアカウントが上限に達したら次のアカウントで
同じ会話を再開します。CodexBar は対応プロバイダが多く（Cursor、Copilot、Gemini など）、1 つの
アカウントを多くの AI ツールで使う方には、そちらが合うかもしれません。

</details>

<details>
<summary>Tally は Keychain にどのようにアクセスしますか？</summary>

使用量は公式 CLI 経由で取得し、アカウント検出では属性のみを確認します。Claude のログイン期限
リーダーは認証情報ドキュメントも読み取りますが、事前確認で Keychain のロックを検出した場合や、
リーダーが信頼されていると確認できない場合はアクセスを省略し、期限は不明のままにします。
確認から読み取りまでの間に Keychain の状態が変わることがあるため、許可ダイアログが表示される
可能性はあります。ログインは引き続き公式 CLI が行い、Tally のログイン処理は認証情報を直接変更しません。

</details>

<details>
<summary>すべてのアカウントが上限に達したら？</summary>

劇的なことは起きません。ダッシュボードはそのまま表示し、`ty claude` は警告して素の
CLI を起動し、自動ハンドオフはループせずその場に留まります。

</details>

<details>
<summary>自動ハンドオフで会話は失われない？</summary>

失われません。次のアカウントで同じセッションの記録を再開します（追記のみ。元の記録が
変更されることはありません）。中断されたツール呼び出しは、切り替え後に一度だけ再実行される
ことがあります。

</details>

<details>
<summary>status line 統合はカスタム status line を壊しませんか？</summary>

壊しません。あなた自身のコマンドは同じ session JSON を受け取ったまま、これまでどおり
実行され続けます。Tally はそこにシグナルを追記するだけで、すでにアカウント名を表示
している場合はその部分を省略します。削除時にはバイト単位で元の登録に復元され、万一
tally バイナリが消えていても、あなたのコマンドを直接実行する形にフォールバックします。

</details>

## 動作要件

- macOS 14+
- [Claude Code](https://claude.com/claude-code) および／または Codex CLI（`~/.codex`）。この Mac
  にどちらもまだ入っていなければ、Tally を初めて開いたときのウィンドウがどちらかをインストールし、
  ログインまで案内します。
- 2 つ目の Claude アカウント：**設定 → アカウント → アカウントを追加**。（上級者向け：実体は config
  ディレクトリを 1 つ増やすだけなので、`CLAUDE_CONFIG_DIR=~/.claude2 claude` を実行してログインする方法でも追加できます。）

## インストール方法

[Releases](https://github.com/jettoai/tally/releases/latest) から最新の公証済み DMG を
ダウンロードし、**Tally.app** をアプリケーションフォルダへドラッグして起動してください。
以降のアップデートはアプリ内で自動的に届きます。

<details>
<summary>ソースからビルドする場合</summary>

```sh
brew install xcodegen   # 初回のみ
git clone https://github.com/jettoai/tally && cd tally
xcodegen generate
xcodebuild build -project Tally.xcodeproj -scheme Tally -configuration Release -destination 'platform=macOS'
xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Release -destination 'platform=macOS'
```

</details>

**設定 → Integrations**
では各項目をワンクリックでインストールでき、削除もきれいに行えます。まとめて扱う
「すべてインストール」スイッチも上にあります：CLI ツール、shell シム（裸の `claude` /
`codex` もポリシーに従うようにする）、status line シグナル、セッションボードの通知フック、
サブエージェント数のフック、クォータ警告のフック、そして `/tally` コマンド付きの
Claude Code スキル。フックの行はどれも同じ約束を守ります：そのイベントに
すでに登録していたものはそのまま動き続け、削除で外れるのは Tally 自身のエントリだけです。
既存アカウントを共有の一式に載せる行もここにありますが、「すべてインストール」からは
意図的に外してあります。これは config home の間で会話を移動させる操作であり、「全部オンに
する」という意味の一押しが、それも意味するとは限らないからです。

シムと `ty claude` の違い：設定のシムを入れ、Claude の「起動アカウント」を「オフ」以外にしておけば、`claude` をそのまま打っても起動前にアカウントが選ばれます。`ty claude`（下の `c` と `cc`）は、シムにはできないことをさらに二つこなします：アカウントが使用量の上限に達すると、会話が自動で別のアカウントに引き継がれます。まだどのアカウントにも余裕がなければ、その場で待って 15 秒ごとに再試行します。また `--continue` は、このディレクトリで Tally が最後に見ていた会話、つまり直近に `ty claude` で動かした会話を ID で開き直します。その記録がない場合や、その会話がもう残っていない場合に限り、開き方を問わずディレクトリ内でいちばん新しい会話に切り替えます。

お好みで shell エイリアスも：

```sh
alias c='ty claude'
alias cc='ty claude --continue'
```

## ローカライズ

Tally は English、繁體中文、简体中文、日本語、한국어、Türkçe の 6 言語を同梱し、設定から再起動なしで即時に切り替えられます。すべての文字列はひとつの Xcode String Catalog
（[`Tally/Resources/Localizable.xcstrings`](Tally/Resources/Localizable.xcstrings)）にあります。言語を追加するには、カタログの列を埋め、そのコードを `AppLocale.supported` と `project.yml` に登録し、設定の言語ピッカーにその言語のネイティブ名を追加します。基準は「翻訳ではなく
OS のネイティブ文言のように読めること」。既存言語の修正も新しい言語と同じく歓迎します。

## コントリビュート

Issue と Pull Request を歓迎します。ビルド環境は上の「ソースからビルドする場合」を
参照してください。プロジェクトを健全に保つ約束事が二つあります：

- `project.yml` が唯一の情報源です。`Tally.xcodeproj` は XcodeGen が生成するもので、
  手で編集しません。
- ユーザーに見える文字列は必ず `L("…")` ヘルパー経由で String Catalog に入れ、
  6 言語すべてを埋めます。

PR はひとつの意図に絞り、「なぜ」を説明に書いてください。

## 謝辞

Tally は、この分野を切り拓いた優れたプロジェクトの道の上にあります：

- [ccusage](https://github.com/ryoppippi/ccusage)：Claude Code のローカルログを使用量の
  洞察に変えた先駆けであり、開発者がどれほど自分の数字を見たいかを示しました。
- [OpenUsage](https://github.com/robinebers/openusage) と
  [AIUsage](https://github.com/sylearn/AIUsage)：メニューバーで一目で分かる使用量メーター
  という形を確立しました。Tally は、その一目を複数アカウントに同時に向けたくて生まれました。
- [Sparkle](https://sparkle-project.org)：アプリ内アップデートを支えています。

## ライセンス

[MIT](LICENSE) © [jetto](https://jetto.ai)

<p align="center"><sub>無料のオープンソース · <a href="https://jetto.ai">Jetto</a> 製 · Claude と Codex のレート制限を監視する macOS メニューバーの AI 使用量モニター</sub></p>
