---
name: my-pr-actions
description: List my open PRs that need my action (reply to comments, resolve conflicts, address change requests, fix CI) with URLs. Single repo = that repo; multi-repo parent directory = all child repos
allowed-tools: Bash(${CLAUDE_SKILL_DIR}/scripts/check.sh:*), Bash(${CLAUDE_PLUGIN_ROOT}/skills/my-pr-actions/scripts/check.sh:*), Bash(gh:*), Bash(git:*), Bash(jq:*)
argument-hint: [--all]
---

# 自分の PR で対応が必要なものを洗い出す

自分 (gh の認証ユーザー) が author の open PR のうち、コメントへの返信・コンフリクトの解消・変更要求への対応・CI の修正など、**自分のアクションが必要なもの**を URL 付きで一覧にします。「対応が必要な PR は？」「自分の PR を確認して」と聞かれたときに使います。

## 対象リポジトリ

カレントディレクトリから決めます (判定は git-worktree-manager の `lib/detect.sh` と同じく `.git` の有無で行う)。

| 実行場所 | 対象 |
|---|---|
| git リポジトリの中 (サブディレクトリ・worktree を含む) | そのリポジトリだけ |
| マルチリポ構成の親ディレクトリ (git 管理外) | 直下で `.git` を持つサブディレクトリすべて |
| git-worktree-manager の `<project>.worktrees/<task>/` | 元の `<project>/` 直下のリポジトリすべて |

- 各リポジトリの `owner/repo` は `upstream` リモート、無ければ `origin` リモートの URL から取ります (fork で作業しているときは upstream 側の PR を見る)。GitHub 以外のリモートは対象外です。
- 対象を直接指定するときは `REPOS="owner/a owner/b"` (空白・カンマ区切り) を渡します。

## 手順

1. 判定スクリプトを実行する。対象リポジトリの自分の open PR を全件取得し、アクションが必要な PR だけを 1 行 1 JSON で出力する (0 件なら何も出力しない)。stderr に対象リポジトリの一覧が出る。

   ```bash
   ${CLAUDE_SKILL_DIR}/scripts/check.sh          # 対応が必要な PR のみ
   ${CLAUDE_SKILL_DIR}/scripts/check.sh --all    # 全 PR (判定の確認用)
   ```

   - スクリプトはこの Skill のフォルダの `scripts/check.sh`。`${CLAUDE_SKILL_DIR}` が展開されていない (`/scripts` の前のパスが存在しない) ときは `${CLAUDE_PLUGIN_ROOT}/skills/my-pr-actions/scripts/check.sh` を使い、それも展開されていなければ `~/.claude` / `~/.config/claude` の下から `**/skills/my-pr-actions/scripts/check.sh` を探して絶対パスで実行する (複数あれば最新のもの)。
   - `$ARGUMENTS` に `--all` があればそのまま渡す。
   - 環境変数: `REPOS` (対象の直接指定)、`ME` (既定は `gh api user` の login)、`IGNORE_CHECKS` (CI 失敗に数えないチェック名のカンマ区切り。承認ポリシーのように自分のアクションではないチェックを外すとき)。
   - ディレクトリごとに `direnv` で `GH_TOKEN` を切り替えているワークスペースでは、`direnv exec <dir> <スクリプト>` で実行する (Bash ツールのシェルには direnv のフックが効かない)。
   - 権限の無いリポジトリ (classic PAT を禁止している org など) は `警告:` を stderr に出して飛ばし、他のリポジトリは続ける。警告が出たら報告に含める。

2. 出力された PR ごとに、`actions` の中身を読んで報告する。
   - 未返信のスレッド / コメント・レビュー本文は、リンク先の本文を `gh api` で読み、何を求められているかを 1〜2 行で要約する。
   - レビュー本文が、インラインスレッドで個別に返信済みの指摘のまとめにすぎないとき (スレッドに無い指摘が残っていないとき) は、「スレッドで返信済み」と添えて要点を空けてよい。スレッドに無い全体指摘や、補足・質問が本文にだけあるときは、それを要約する。
   - CI 失敗は `gh run view <run-id> --log-failed` で原因の見立てを数行にまとめるところまでにとどめる (深追いしない)。

3. 結果を次の形式で報告する。

   | PR | 必要なアクション | 要点 |
   |---|---|---|
   | <PR の URL> | コンフリクト解消 など | 1〜2 行 |

4. 対応が必要な PR が 0 件なら、「対応が必要な PR はありません」と確認した件数を書いたうえで、`--all` を実行して全 PR のステータスを一覧にする。`status` フィールド (承認済み / レビュー待ち / マージ可能 / <base> に遅れ / stale ラベルあり 等) をそのまま使い、リポジトリ名でまとめて表にする。

   ```bash
   ${CLAUDE_SKILL_DIR}/scripts/check.sh --all | jq -r '"\(.url)\t\(.title)\t\(.status)"' | sort
   ```

   | PR | タイトル | ステータス |
   |---|---|---|
   | <PR の URL> | <タイトル> | 承認済み / マージ可能 |

## 判定基準

### アクションが必要とみなすもの

| 条件 | 判定方法 |
|---|---|
| コンフリクトしている | `mergeable == CONFLICTING` |
| 変更要求を受けている | レビュー状態が `CHANGES_REQUESTED` |
| 承認前に、dismiss されたレビュアーへ再レビューをリクエストしていない | 人間のレビュアーの最新のレビューが `DISMISSED` で、そのレビュアーが今のレビューリクエスト (`reviewRequests`) に入っていない。リクエストし直していれば相手の対応待ちなので対象外 |
| 未解決のレビュースレッドに返信していない (bot のスレッドも含む) | 未解決スレッドのうち、次のどれかに当たるもの。(1) 最後のコメントが自分以外の人間。(2) 自分の返信が 1 つも無い (CodeRabbit など bot だけのスレッド。outdated は除く)。(3) 最後のコメントが bot で、自分の返信を受けて「解決扱いにしない」と述べている (文言は `check.sh` の `BOT_KEEP_OPEN`)。承認済み PR では、最後の承認より前に付いたスレッドだけを対象にする |
| 会話欄のコメント・レビュー本文に返信していない | 他人 (人間) の会話欄のコメントと、本文のあるレビュー (`DISMISSED` を除く) のうち、会話欄での自分の最後の発言 (コメントか本文のあるレビュー) より後に付いたもの。メンションの有無と承認状態は問わない。LGTM だけの本文と 1 行のスラッシュコマンド (`/deploy` 等) は除く |
| CI が失敗している | 最新コミットのチェックが失敗している (同名チェックは最新の実行だけを見る) |

レビュー状態は `reviewDecision` を使う。ただし必須レビューを設定していないリポジトリでは null になるので、そのときはレビュアーごとに最新の `APPROVED` / `CHANGES_REQUESTED` / `DISMISSED` から判定する。`COMMENTED` は状態を変えない。

### CI の読み方

- まず `statusCheckRollup` (CheckRun と commit status) から読む (出力の `ciSource: "statusCheckRollup"`)。
- Checks 権限の無いトークン (fine-grained PAT など) では CheckRun が `FORBIDDEN` になるので、そのときだけ commit status と Actions の workflow run / job (Actions: Read で読める) から読む (`ciSource: "actions"`)。この場合、GitHub Actions 以外の Check App の結果は見えない。

### アクション不要とみなすもの (報告に含めない)

- **承認後に付いたレビュースレッド**: 承認済み PR で、最後の承認より後に付いた推奨・提案のスレッドは、未解決のままでも返信は不要 (承認より前から残っている未返信のスレッドは対象)。
- **base に遅れている (`BEHIND`)**: コンフリクトしていなければ、ブランチの更新は不要。
- **マージできる状態 (承認済み・CI 成功)**: マージは対象外。
- **`stale` ラベル**: 自動クローズの設定があっても対象外。
- **レビュー待ち (`REVIEW_REQUIRED`)**: 他の人の対応待ちなので対象外。
- **bot の会話欄のコメントとレビュー本文** (AI レビューのサマリーや github-actions[bot] の通知など `__typename == "Bot"`): 返信の要否の判定に使わない。bot の指摘はレビュースレッドとして判定する。
- **outdated の bot スレッド**: 自分の返信が無くても、コードが変わって outdated になったものは対象外。
- **`IGNORE_CHECKS` に挙げたチェック**: CI 失敗に数えない。

基準を変えるときは、`scripts/check.sh` の jq と上の表を両方更新する。
