#!/usr/bin/env bash
# 合集预览包（用户定的，2026-12-15）：所有打了「🚀 预览包」标签的 PR 合成一个包，
# 用户装一次、照一份清单试完，回一句哪几个行。四个项目（Keel、Tempo、komari-ios、
# Beam）用同一份脚本，改了就四处一起改。
#
#   scripts/preview-batch.sh plan                 # preview-batch.yml 调：合并、推分支、开构建
#   scripts/preview-batch.sh publish <ipa> <版本>  # 构建工作流的预览任务调：发预发布 preview
#
# plan：在 main 最新提交上按 PR 编号从小到大，依次合进每个带标签、开着、同仓库、
# 非草稿的 PR。叠在一起的 PR 也这样合（下面那个已经在上面那个里，再合一次没关系）。
# 跳过的：冲突的；叠在跳过的 PR 上的（不然会把下面那个偷偷带进来）；改了
# .github/workflows/ 的（GITHUB_TOKEN 推不了改工作流的提交）；EXCLUDE 里点名的。
# 结果加一个空提交写上“规格”，强推到分支 preview-batch，在这个分支上跑构建工作流
# （BUILD_WORKFLOW，参数 BUILD_INPUTS）。规格和分支上现有的一样就不重打（FORCE=1 照打）。
# 一个都合不进来，就删掉预发布 preview 和分支，停掉分支上还在跑的构建。
#
# publish：分支还停在这次构建的提交上才发（被更新的一轮取代了就不发）。预发布 preview
# 原地更新（固定文件名，先传包再改正文），链接一直能用。正文是按 PR 列的“要试”清单，
# 摘自各 PR 描述里讲要试什么的那一节（标题带“试”“确认”，不算“测试”）；和上一包比新增、更新了的 PR 标出来。
# 每个相关 PR 下留一条评论（之后改同一条）。
#
# 本地试 plan：DRY_RUN=1 GITHUB_REPOSITORY=owner/repo scripts/preview-batch.sh plan
# （在一份克隆里跑，只合并、打印，不推、不开构建、不删、不留评论）。
set -euo pipefail

repo=${GITHUB_REPOSITORY:?}
label='🚀 预览包'
branch=preview-batch
tag=preview
marker='<!-- preview-batch -->'
page="${GITHUB_SERVER_URL:-https://github.com}/$repo/releases/tag/$tag"
tmp=${RUNNER_TEMP:-/tmp}

# 在 PR 下留一条评论（已有就改那一条）。
comment() {
    local pr=$1 body="$marker
$2" id
    id=$(gh api --paginate "repos/$repo/issues/$pr/comments" \
        --jq ".[] | select(.user.login == \"github-actions[bot]\" and (.body | startswith(\"$marker\"))) | .id" | head -n 1)
    if [ -n "$id" ]; then
        gh api -X PATCH "repos/$repo/issues/comments/$id" -f body="$body" >/dev/null
    else
        gh api "repos/$repo/issues/$pr/comments" -f body="$body" >/dev/null
    fi
}

# 分支上还在排队或在跑的构建，全停掉。
cancel_runs() {
    local status run
    for status in queued in_progress waiting pending requested; do
        for run in $(gh api -X GET "repos/$repo/actions/runs" -f branch="$branch" -f status="$status" -F per_page=50 \
            --jq '.workflow_runs[].id' 2>/dev/null || true); do
            gh run cancel "$run" -R "$repo" >/dev/null 2>&1 || true
        done
    done
}

# 要合的 PR：“编号 提交 分支 base”。带标签的，加上它们叠在上面的那条链（#68 叠在没打
# 标签的 #67 上，合 #68 就带进了 #67，清单里也得有 #67）。被叠的排在叠在它上面的前面
# （按层数，同一层按编号），这样下面那个没进来时，上面的也能跟着跳过。
# 列 PR 失败就整个失败：不能当成“没有 PR”去删现有的包。
batch_prs() {
    declare -A number_of=() line_of=() take=()
    local list number sha head base labelled depth
    list=$(gh pr list -R "$repo" --state open --limit 200 \
        --json number,headRefOid,headRefName,baseRefName,isDraft,isCrossRepository,labels \
        --jq ".[] | select((.isDraft | not) and (.isCrossRepository | not)) | \"\\(.number) \\(.headRefOid) \\(.headRefName) \\(.baseRefName) \\([.labels[].name] | index(\"$label\") != null)\"")
    while read -r number sha head base labelled; do
        [ -n "$number" ] || continue
        number_of[$head]=$number
        line_of[$number]="$number $sha $head $base"
        if [ "$labelled" = true ]; then take[$number]=1; fi
    done <<< "$list"
    for number in "${!take[@]}"; do
        base=$(cut -d' ' -f4 <<< "${line_of[$number]}")
        while [ -n "${number_of[$base]:-}" ] && [ -z "${take[${number_of[$base]}]:-}" ]; do
            take[${number_of[$base]}]=1
            base=$(cut -d' ' -f4 <<< "${line_of[${number_of[$base]}]}")
        done
    done
    for number in "${!take[@]}"; do
        depth=0
        base=$(cut -d' ' -f4 <<< "${line_of[$number]}")
        while [ -n "${number_of[$base]:-}" ] && [ "$depth" -lt 50 ]; do
            depth=$((depth + 1))
            base=$(cut -d' ' -f4 <<< "${line_of[${number_of[$base]}]}")
        done
        echo "$depth ${line_of[$number]}"
    done | sort -k1,1n -k2,2n | cut -d' ' -f2-
}

# 正文里“没进来”那一节换成现在的（合集本身没变、不重打时用）。
update_skipped_notes() {
    local body section
    body=$(gh release view "$tag" -R "$repo" --json body --jq .body 2>/dev/null) || return 0
    section=$(for line in "$@"; do echo "- $line"; done)
    if [ -n "$section" ]; then section="### 没进来
$section"; fi
    SECTION=$section awk '
        /^### 没进来/ { drop = 1; next }
        /^规格：/ { if (ENVIRON["SECTION"] != "") printf "%s\n\n", ENVIRON["SECTION"]; drop = 0 }
        drop { next }
        { print }
    ' <<< "$body" > "$tmp/preview-batch-notes.md"
    gh release edit "$tag" -R "$repo" --notes-file "$tmp/preview-batch-notes.md" >/dev/null
}

plan() {
    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git fetch -q origin "+refs/heads/main:refs/remotes/origin/main"
    git checkout -q --detach origin/main
    local main_sha
    main_sha=$(git rev-parse HEAD)

    local candidates
    candidates=$(batch_prs)
    local spec="main=${main_sha:0:12}" included=() skipped=() skipped_heads=" "
    local number sha head base reason
    while read -r number sha head base; do
        [ -n "$number" ] || continue
        reason=
        if [[ " ${EXCLUDE:-} " == *" $number "* || " ${EXCLUDE:-} " == *" #$number "* ]]; then
            reason="这次手动排除了"
        elif [[ "$skipped_heads" == *" $base "* ]]; then
            reason="叠在没进来的分支 $base 上"
        else
            git fetch -q origin "+refs/pull/$number/head:refs/preview/$number"
            if [ -n "$(git diff --name-only "$main_sha...$sha" -- .github/workflows)" ]; then
                reason="改了 CI 工作流，合集里放不了，要单独看"
            elif git merge -q --no-ff --no-edit -m "合集预览包：合进 #$number" "$sha" >/dev/null 2>&1; then
                included+=("$number")
                spec="$spec #$number=${sha:0:12}"
                continue
            else
                git merge --abort
                reason="和 main 或先合进来的 PR 冲突，rebase 一下"
            fi
        fi
        skipped+=("#$number $reason")
        skipped_heads="$skipped_heads$head "
    done <<< "$candidates"

    echo "规格：$spec"
    local line
    for line in ${skipped[@]+"${skipped[@]}"}; do echo "没进来：$line"; done

    if [ "${DRY_RUN:-0}" = 1 ]; then
        git log --oneline "$main_sha..HEAD"
        return
    fi
    # 没进来的每次都在 PR 下说明（合集本身没变、不重打时也要说）。
    for line in ${skipped[@]+"${skipped[@]}"}; do
        number=${line%% *}
        comment "${number#\#}" "📦 **没进合集预览包**：${line#* }。" || true
    done

    if [ ${#included[@]} -eq 0 ]; then
        echo "没有能合的 PR：删掉合集预览包"
        cancel_runs
        gh release delete "$tag" -R "$repo" --cleanup-tag --yes 2>/dev/null || true
        git push -q origin --delete "$branch" 2>/dev/null || true
        return
    fi

    if [ "${FORCE:-0}" != 1 ]; then
        # 已经发出去的就是这一包：只更新“没进来”。
        local published tip current
        # 预发布里确实有 IPA 才算发出去了（替换安装包时先删后传，传失败就只剩正文）。
        published=$(gh release view "$tag" -R "$repo" --json body,assets \
            --jq 'select([.assets[].name | endswith(".ipa")] | any) | .body' 2>/dev/null | sed -n 's/^规格：//p' || true)
        if [ "$published" = "$spec" ]; then
            echo "已经发出去的就是这一包，不重打"
            # 中间可能已经开始打别的组合（比如加了 B 又去掉）：停掉，删掉分支，
            # 它就算打完也不会发（publish 只认分支还指着自己的构建）。
            cancel_runs
            git push -q origin --delete "$branch" 2>/dev/null || true
            update_skipped_notes ${skipped[@]+"${skipped[@]}"}
            return
        fi
        # 这一包正在打（分支上是它，而且有构建在排队或在跑）。上次推了分支却没开成构建，
        # 或者构建失败了，就再推一次、再开一次。
        # 分支可能还没有（第一包，或删过）：读不到就当没有。
        tip= current=
        read -r tip current < <(gh api "repos/$repo/commits/$branch" \
            --jq '"\(.sha) \(.commit.message | split("\n") | map(select(startswith("规格："))) | first // "" | ltrimstr("规格："))"' 2>/dev/null || true) || true
        if [ -n "${tip:-}" ] && [ "$current" = "$spec" ] &&
            [ "$(gh api -X GET "repos/$repo/actions/runs" -f branch="$branch" -f head_sha="$tip" \
                --jq '[.workflow_runs[] | select(.status != "completed")] | length')" -gt 0 ]; then
            echo "这一包正在打，不重开"
            return
        fi
    fi

    {
        echo "合集预览包"
        echo
        echo "规格：$spec"
        for line in ${skipped[@]+"${skipped[@]}"}; do echo "没进来：$line"; done
    } > "$tmp/preview-batch-message"
    git commit -q --allow-empty -F "$tmp/preview-batch-message"
    cancel_runs
    git push -q --force origin "HEAD:refs/heads/$branch"
    # shellcheck disable=SC2086 # BUILD_INPUTS 是几个 -f 参数
    gh workflow run "${BUILD_WORKFLOW:?}" -R "$repo" --ref "$branch" ${BUILD_INPUTS:-}
    echo "已在 $branch 上开始构建（$BUILD_WORKFLOW）"
}

# PR 描述里讲要试什么的那一节（## 要试、## 需要试、## 要在预览包上确认…，不算“测试”），
# 到同级或更高一级的下一个标题为止。
checklist() {
    gh pr view "$1" -R "$repo" --json body --jq .body | tr -d '\r' | awk '
        /^#+ / {
            level = match($0, /[^#]/) - 1
            if (on && level <= start) exit
            if (!on && $0 !~ /测试/ && $0 ~ /试|确认|要验|验什么/) { on = 1; start = level; next }
        }
        on && !/Generated with \[Claude Code\]/ { print }
    ' | sed -e '/./,$!d' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
}

publish() {
    local ipa=${1:?ipa} version=${2:?version} sha=${GITHUB_SHA:?}
    local tip
    tip=$(gh api "repos/$repo/commits/$branch" --jq .sha 2>/dev/null || true)
    if [ "$tip" != "$sha" ]; then
        echo "分支 $branch 现在是 ${tip:0:7}（或没了），这次构建的是 ${sha:0:7}：不发"
        return
    fi
    local message spec previous
    message=$(gh api "repos/$repo/commits/$sha" --jq .commit.message)
    spec=$(sed -n 's/^规格：//p' <<< "$message")
    previous=$(gh release view "$tag" -R "$repo" --json body --jq .body 2>/dev/null | sed -n 's/^规格：//p' || true)

    local notes="$tmp/preview-batch-notes.md" item number title list mark
    {
        echo "合集预览包，版本号按下一版 $version 写。不是正式版：App 的更新检查看不到它。"
        echo
        echo "在 main \`${spec%% *}\` 上合进了下面这些 PR。试完回一句哪几个行、哪几个不行，比如“#71 行，#68 不行：底栏上方点不到列表”。🆕 是这一包新加的，🔄 是比上一包有更新的。"
        for item in ${spec#* }; do
            number=${item%%=*}
            number=${number#\#}
            title=$(gh pr view "$number" -R "$repo" --json title --jq .title)
            mark=
            if [[ " $previous " != *" #$number="* ]]; then
                mark="🆕 "
            elif [[ " $previous " != *" $item "* ]]; then
                mark="🔄 "
            fi
            echo
            echo "### $mark#$number $title"
            list=$(checklist "$number")
            if [ -n "$list" ]; then echo "$list"; else echo "（PR 描述里没写要试什么）"; fi
        done
        if grep -q '^没进来：' <<< "$message"; then
            echo
            echo "### 没进来"
            sed -n 's/^没进来：/- /p' <<< "$message"
        fi
        echo
        echo "规格：$spec"
    } > "$notes"

    # 固定文件名，原地替换：链接一直是同一个。
    local file
    file="$(dirname "$ipa")/$(basename "$ipa" | sed -E 's/-.*//')-preview-unsigned.ipa"
    [ "$ipa" = "$file" ] || mv "$ipa" "$file"
    if gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
        # 先把旧规格作废：传完包、改正文前断了的话，下一轮不会把新包当成旧的那包。
        gh release edit "$tag" -R "$repo" --notes "正在换成新的一包（${sha:0:7}）……

规格：更新中"
        gh release upload "$tag" "$file" -R "$repo" --clobber
        gh release edit "$tag" -R "$repo" --title "合集预览包（${sha:0:7}）" --notes-file "$notes"
    else
        gh release create "$tag" "$file" -R "$repo" \
            --target "$sha" \
            --title "合集预览包（${sha:0:7}）" \
            --notes-file "$notes" \
            --prerelease \
            --latest=false
    fi
    echo "发好了：$page"

    # 发的过程中排合集换掉或删掉了分支：刚发的可能已经过期，马上重排一次，让对的那包顶上来
    # （定时的那轮也会兜底）。
    tip=$(gh api "repos/$repo/commits/$branch" --jq .sha 2>/dev/null || true)
    if [ "$tip" != "$sha" ]; then
        echo "发的时候分支变成了 ${tip:0:7}（或没了）：重排合集"
        gh workflow run preview-batch.yml -R "$repo" --ref main || true
        return
    fi

    for item in ${spec#* }; do
        number=${item%%=*}
        comment "${number#\#}" "📦 **在合集预览包里**（${sha:0:7}，和别的 PR 合在一起打的）：$page

装上照页面里本 PR 那一节试。任何一个 PR 再推提交，整包都会重打。" || true
    done
}

case "${1:-}" in
    plan) plan ;;
    publish) shift; publish "$@" ;;
    *) echo "用法：$0 plan | publish <ipa> <版本>" >&2; exit 2 ;;
esac
