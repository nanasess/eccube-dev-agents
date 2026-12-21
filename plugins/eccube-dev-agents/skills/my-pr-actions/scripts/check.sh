#!/usr/bin/env bash
# 自分 (gh の認証ユーザー) が author の open PR のうち、自分のアクションが必要なものを列挙する。
# 判定基準は ../SKILL.md を参照。出力は 1 PR 1 行の JSON (actions が空でない PR のみ)。
#   --all を付けると、アクション不要な PR も status 付きで出力する。
#
# 対象リポジトリ (カレントディレクトリから決める):
#   - git リポジトリの中: そのリポジトリだけ
#   - それ以外 (マルチリポ構成の親ディレクトリ): 直下で .git を持つサブディレクトリすべて
#     git-worktree-manager の <project>.worktrees/<task> の中では、元の <project> を基準にする
#   各リポジトリの owner/repo は upstream リモート、無ければ origin リモートの URL から取る。
#
# 環境変数:
#   REPOS          対象を owner/repo の空白・カンマ区切りで直接指定する (自動検出しない)
#   ME             自分の login (既定: gh api user)
#   IGNORE_CHECKS  CI 失敗に数えないチェック名のカンマ区切り (例: approval-policy)
set -euo pipefail

ME="${ME:-$(gh api user --jq .login)}"
SHOW_ALL=0
[[ "${1:-}" == "--all" ]] && SHOW_ALL=1
IGNORED_CHECKS=$(jq -Rc 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))' <<<"${IGNORE_CHECKS:-}")

# GitHub のリモート URL から owner/repo を取り出す。GitHub 以外は何も出さない
remote_to_slug() {
  sed -nE 's#^(git@|ssh://git@|https://|http://)github\.com[:/]([^/]+)/([^/]+)$#\2/\3#p' <<<"${1%/}" | sed -E 's#\.git$##'
}

discover_repos() {
  if [[ -n "${REPOS:-}" ]]; then
    local slugs
    read -ra slugs <<<"${REPOS//,/ }"
    printf '%s\n' "${slugs[@]}"
    return
  fi
  local dirs=() top root d url
  if top=$(git rev-parse --show-toplevel 2>/dev/null); then
    dirs=("$top")
  else
    root="$PWD"
    case "$root" in
      *.worktrees/*) root="${root%%.worktrees/*}" ;;
      *.worktrees) root="${root%.worktrees}" ;;
    esac
    for d in "$root"/*/; do
      d="${d%/}"
      [[ -e "$d/.git" ]] && dirs+=("$d")
    done
  fi
  for d in "${dirs[@]}"; do
    url=$(git -C "$d" remote get-url upstream 2>/dev/null || git -C "$d" remote get-url origin 2>/dev/null) || continue
    remote_to_slug "$url"
  done | sort -u
}

# shellcheck disable=SC2016 # GraphQL の変数なので展開しない
QUERY='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
  url title isDraft mergeable mergeStateStatus reviewDecision baseRefName
  labels(first:30){nodes{name}}
  reviews(last:100){nodes{author{__typename login} state submittedAt body url}}
  reviewRequests(first:50){nodes{requestedReviewer{... on User{login}}}}
  comments(last:50){nodes{author{__typename login} createdAt body url}}
  reviewThreads(first:100){nodes{isResolved isOutdated
    comments(first:50){nodes{author{__typename login} createdAt url}}
    lastComment: comments(last:1){nodes{body}}}}
  commits(last:1){nodes{commit{oid status{contexts{context state createdAt targetUrl}}}}}
}}}'

# bot (CodeRabbit など) が自分の返信を受けて、指摘を解決扱いにしないと述べた文言
BOT_KEEP_OPEN='(解決扱いにしません|対応済みにはしません|未解決のまま|keep (this|the) (comment|thread|issue|finding) open|leav(e|ing) (this|it) (open|unresolved)|not (yet )?(be )?(marked|considered) (as )?resolved)'

# CI の結果はまず statusCheckRollup (CheckRun + commit status) から読む。
# fine-grained PAT など Checks 権限の無いトークンでは CheckRun が読めずエラーになるので、
# そのときだけ commit status と Actions の workflow run (Actions: Read で読める) から読む。
# shellcheck disable=SC2016
ROLLUP_QUERY='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
  commits(last:1){nodes{commit{statusCheckRollup{contexts(first:100){nodes{__typename
    ... on CheckRun{name status conclusion startedAt completedAt detailsUrl}
    ... on StatusContext{context state createdAt targetUrl}
  }}}}}}
}}}'

# 出力: [{name, ok, at, url}]。ok=false が失敗 (実行中・成功・スキップは ok)
checks_from_rollup() {
  jq -c '[.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [] | .[]
    | if .__typename == "CheckRun" then
        {name, ok: (.status != "COMPLETED" or (.conclusion | IN("SUCCESS","SKIPPED","NEUTRAL"))),
         at: (.completedAt // .startedAt // ""), url: .detailsUrl}
      else
        {name: .context, ok: (.state | IN("SUCCESS","PENDING","EXPECTED")), at: .createdAt, url: .targetUrl}
      end]'
}

checks_from_actions() {
  local owner="$1" repo="$2" pr_json="$3" sha run jobs
  sha=$(jq -r '.data.repository.pullRequest.commits.nodes[0].commit.oid' <<<"$pr_json")
  {
    # commit status
    jq -c '.data.repository.pullRequest.commits.nodes[0].commit.status.contexts // [] | .[]
      | {name: .context, ok: (.state | IN("SUCCESS","PENDING","EXPECTED")), at: .createdAt, url: .targetUrl}' <<<"$pr_json"
    # ワークフローごとに最新の run を採り、失敗した run だけジョブ単位に展開する
    # (失敗したジョブ名とジョブの URL を出すため)。失敗ジョブが無い run (起動失敗など) は run のまま残す
    gh api "repos/$owner/$repo/actions/runs?head_sha=$sha&per_page=100" \
      --jq '[.workflow_runs | group_by(.name)[] | max_by(.created_at) | {id, name, status, conclusion, html_url, updated_at}]' </dev/null |
      jq -c '.[]' |
      while read -r run; do
        if jq -e '.status == "completed" and (.conclusion | IN("success","skipped","neutral") | not)' <<<"$run" >/dev/null; then
          jobs=$(gh api "repos/$owner/$repo/actions/runs/$(jq -r .id <<<"$run")/jobs?per_page=100" \
            --jq '[.jobs[] | select(.conclusion | IN("success","skipped","neutral") | not)
                   | {name, ok: false, at: (.completed_at // ""), url: .html_url}]' </dev/null)
          if [[ "$jobs" == "[]" ]]; then
            jq -c '{name, ok: false, at: (.updated_at // ""), url: .html_url}' <<<"$run"
          else
            jq -c '.[]' <<<"$jobs"
          fi
        else
          jq -c '{name, ok: true, at: (.updated_at // ""), url: .html_url}' <<<"$run"
        fi
      done
  } | jq -sc .
}

mapfile -t repos < <(discover_repos)
if [[ ${#repos[@]} -eq 0 ]]; then
  echo "対象の GitHub リポジトリが見つかりません ($PWD)。REPOS=owner/repo で指定できます" >&2
  exit 1
fi
echo "対象: ${repos[*]}" >&2

for slug in "${repos[@]}"; do
  owner="${slug%%/*}" repo="${slug#*/}"
  # 1 リポジトリの取得に失敗しても (権限の無い org など) 他のリポジトリは続ける
  if ! nums=$(gh pr list --repo "$slug" --author "$ME" --state open --limit 200 --json number --jq '.[].number' </dev/null); then
    echo "警告: $slug の PR 一覧を取得できませんでした" >&2
    continue
  fi
  while read -r num; do
    [[ -n "$num" ]] || continue
    if ! pr_json=$(gh api graphql -f query="$QUERY" -f o="$owner" -f r="$repo" -F n="$num" </dev/null); then
      echo "警告: $slug#$num を取得できませんでした" >&2
      continue
    fi
    if rollup=$(gh api graphql -f query="$ROLLUP_QUERY" -f o="$owner" -f r="$repo" -F n="$num" </dev/null 2>/dev/null) &&
       jq -e '(.errors | not) and .data.repository.pullRequest != null' <<<"$rollup" >/dev/null; then
      ci_source=statusCheckRollup
      checks=$(checks_from_rollup <<<"$rollup")
    else
      ci_source=actions
      checks=$(checks_from_actions "$owner" "$repo" "$pr_json")
    fi
    jq -c --arg me "$ME" --argjson ignored "$IGNORED_CHECKS" --argjson all "$SHOW_ALL" \
      --argjson checks "$checks" --arg ciSource "$ci_source" --arg keepOpen "$BOT_KEEP_OPEN" '
      .data.repository.pullRequest as $p
      # 会話欄での自分の最後の発言 (会話欄のコメントと、本文のあるレビュー)
      | ([($p.comments.nodes[] | select(.author.login == $me) | .createdAt),
          ($p.reviews.nodes[] | select(.author.login == $me and .body != "") | .submittedAt)]
         | max // "") as $myLast
      # 他人の最後の承認。承認済み PR では、これより前に付いた指摘だけを返信の対象に残す
      | ([$p.reviews.nodes[] | select(.author.login != $me and .state == "APPROVED") | .submittedAt]
         | max) as $approvedAt
      # reviewDecision は必須レビュー未設定のリポジトリで null になるので、レビュー履歴からも判定する。
      # レビュアーごとに最新の APPROVED / CHANGES_REQUESTED / DISMISSED を採る (COMMENTED は状態を変えない)
      | ([$p.reviews.nodes[] | select(.author.login != $me)
          | select(.state | IN("APPROVED","CHANGES_REQUESTED","DISMISSED"))]
         | group_by(.author.login) | map(max_by(.submittedAt).state)) as $states
      | ($p.reviewDecision // (if ($states | index("CHANGES_REQUESTED")) then "CHANGES_REQUESTED"
                               elif ($states | index("APPROVED")) then "APPROVED" else null end)) as $decision
      # 再レビューのリクエストが必要なレビュアー: 人間のレビュアーで、最新のレビューが DISMISSED のまま
      # (その後に APPROVED / CHANGES_REQUESTED を出していない) で、今のレビューリクエストに入っていない人。
      # リクエストし直していれば相手の対応待ちなので対象外
      | ([$p.reviewRequests.nodes[].requestedReviewer.login // empty]) as $requested
      | ([$p.reviews.nodes[] | select(.author.login != $me and .author.__typename != "Bot")
          | select(.state | IN("APPROVED","CHANGES_REQUESTED","DISMISSED"))]
         | group_by(.author.login) | map(max_by(.submittedAt))
         | map(select(.state == "DISMISSED") | .author.login)
         | map(select(. as $who | $requested | index($who) | not))) as $rerequest
      # 失敗チェック: 同名のものは最新の実行だけを見る
      | ([$checks[] | select(.name | IN($ignored[]) | not)]
         | group_by(.name) | map(max_by(.at)) | map(select(.ok | not)) | map("\(.name) \(.url)")) as $failed
      # 未解決のレビュースレッドで返信が必要なもの (bot のスレッドも含む)。
      # 承認済み PR では、承認より前に付いたスレッドだけを残す
      | ([$p.reviewThreads.nodes[] | select(.isResolved | not)
          | .comments.nodes as $c | $c[-1] as $last
          | select($decision != "APPROVED" or $approvedAt == null or $c[0].createdAt < $approvedAt)
          # 最後の発言が自分以外の人間
          | if ($last.author.login != $me and $last.author.__typename != "Bot") then $c[0].url
          # 自分の返信が 1 つも無い (bot だけのスレッド。outdated は除く)
            elif ($c | any(.author.login == $me) | not) and (.isOutdated | not) then $c[0].url
          # 自分の返信に bot が「解決扱いにしない」と返している
            elif $last.author.__typename == "Bot" and ((.lastComment.nodes[0].body // "") | test($keepOpen; "i")) then $last.url
            else empty end]) as $threads
      # 会話欄のコメントとレビュー本文で、自分の最後の発言より後に付いた他人 (人間) のもの。
      # メンションの有無は問わない。本文の無いレビュー、LGTM だけのもの、1 行のスラッシュコマンド (/deploy 等) は除く
      | ([($p.comments.nodes[] | {at: .createdAt, author, body, url}),
          ($p.reviews.nodes[] | select(.state != "DISMISSED") | {at: .submittedAt, author, body, url})]
         | map(select(.author.login != $me and .author.__typename != "Bot"))
         | map(select(.body | test("\\S")))
         | map(select(.body | test("^\\s*(LGTM|👍)[!.。！\\s]*$"; "i") | not))
         | map(select(.body | test("^\\s*/[\\w-]+[^\\n]*\\s*$") | not))
         | map(select(.at > $myLast)) | sort_by(.at) | map(.url)) as $remarks
      # PR の現状 (誰の対応待ちか・注意点)。--all での一覧表示用
      | ([
           (if $p.isDraft then "Draft" else empty end),
           (if $decision == "APPROVED" then "承認済み"
            elif $decision == "CHANGES_REQUESTED" then "変更要求あり"
            else "レビュー待ち" end),
           (if $p.mergeStateStatus == "CLEAN" then "マージ可能" else empty end),
           (if $p.mergeStateStatus == "BEHIND" then "\($p.baseRefName) に遅れ (BEHIND)" else empty end),
           (if ([$p.labels.nodes[].name] | index("stale")) then "stale ラベルあり" else empty end)
         ] | join(" / ")) as $status
      | {url: $p.url, title: $p.title, reviewDecision: $decision, mergeable: $p.mergeable,
         mergeStateStatus: $p.mergeStateStatus, status: $status, ciSource: $ciSource,
         actions: ([
           (if $p.mergeable == "CONFLICTING" then "コンフリクト解消" else empty end),
           (if $decision == "CHANGES_REQUESTED" then "変更要求への対応" else empty end),
           (if ($threads | length) > 0 then "未返信のレビュースレッド: \($threads | join(" "))" else empty end),
           (if $decision != "APPROVED" and ($rerequest | length) > 0 then "再レビューのリクエスト: \($rerequest | join(", "))" else empty end),
           (if ($remarks | length) > 0 then "未返信のコメント・レビュー本文: \($remarks | join(" "))" else empty end),
           (if ($failed | length) > 0 then "CI 失敗: \($failed | join(", "))" else empty end)
         ])}
      | select($all == 1 or (.actions | length) > 0)' <<<"$pr_json"
  done <<<"$nums"
done
