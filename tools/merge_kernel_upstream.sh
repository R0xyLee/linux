#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0+
set -euo pipefail

die()
{
	printf '%s\n' "$*" >&2
	exit 1
}

usage()
{
	cat <<'EOF'
用法  ./merge_kernel_upstream.sh <上游标签>
      ./merge_kernel_upstream.sh --help

参数
  <上游标签>  本地已有的上游签名附注标签，例如 v6.18.65。
  -h, --help 显示帮助并退出。

运行前
  切换到要更新的本地内核分支，先结束正在进行的 merge、rebase 等 Git 操作。
  从上游获取标签，准备好验证标签所需的公钥，并配置 Git 的 GPG 提交签名密钥。

示例（在内核仓库根目录，假定 upstream 远端已配置）
  git fetch upstream tag v6.18.65
  ./merge_kernel_upstream.sh v6.18.65

从 SDK 根目录也可执行 ./kernel/merge_kernel_upstream.sh v6.18.65。

环境变量
  KERNEL_DIR  内核 Git 工作树根目录，默认使用脚本所在目录。
  TMPDIR      临时 worktree 的父目录，默认 /tmp。
  GPG_TTY     GPG 签名提示使用的终端，交互运行时可由脚本自动设置。

执行结果
  验证上游标签后，在临时 worktree 中预合并，并检查本地文件是否会被覆盖。
  有冲突或覆盖风险时退出并保留当前分支。已包含该标签时直接退出。
  检查通过后创建并验证 GPG 签名的合并提交，再快进更新当前分支。
  此操作仅更新本地内核仓库。推送和更新 manifest pin 需单独执行。
EOF
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
	usage
	exit 0
fi
if (($# != 1)); then
	usage >&2
	exit 2
fi

tag=$1
tag_ref="refs/tags/$tag"
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cd -- "${KERNEL_DIR:-"$script_dir"}" || die "无法进入内核源码目录。"
[[ "$(git rev-parse --show-toplevel)" == "$(pwd -P)" ]] || die "请指定内核 Git 工作树的根目录。"
branch=$(git symbolic-ref --quiet HEAD) || die "请先切换到要更新的内核分支。"
head=$(git rev-parse --verify HEAD)

check_checkout()
{
	local state
	[[ "$(git symbolic-ref --quiet HEAD)" == "$branch" &&
	   "$(git rev-parse --verify HEAD)" == "$head" ]] ||
		die "当前分支或提交已变化，请重新运行。"
	for state in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply sequencer; do
		[[ ! -e "$(git rev-parse --git-path "$state")" ]] ||
			die "当前工作树存在未完成的 Git 操作，请先处理。"
	done
}

check_checkout
git check-ref-format "$tag_ref" || die "标签名称无效。"
tag_object=$(git rev-parse --verify --quiet "$tag_ref^{tag}") ||
	die "本地缺少附注标签 $tag，请先从上游获取。"
upstream=$(git rev-parse --verify "$tag_object^{commit}")
git verify-tag "$tag_object" || die "上游标签 $tag 的签名验证失败。"

if git merge-base --is-ancestor "$upstream" "$head"; then
	printf '%s 已包含 %s。\n' "${branch#refs/heads/}" "$tag"
	exit 0
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/nxp-kernel-merge.XXXXXX")
preview="$scratch/worktree"
message="$scratch/message"
added_paths="$scratch/added-paths"

cleanup()
{
	local file
	if [[ -e "$preview/.git" ]]; then
		git worktree remove --force "$preview" || return
	fi
	for file in "$message" "$added_paths"; do
		[[ ! -e "$file" ]] || unlink "$file"
	done
	rmdir -- "$scratch" || printf '临时目录保留在 %s。\n' "$scratch" >&2
}

check_ignored_files()
{
	local path ignored
	local -a candidates=()

	# read-tree permits overwriting ignored files by default.
	git diff --no-renames --diff-filter=A --name-only -z "$head" "$tree" > "$added_paths"
	while IFS= read -r -d '' path; do
		[[ ! -e "$path" && ! -L "$path" ]] || candidates+=("$path")
		while [[ "$path" == */* ]]; do
			path=${path%/*}
			if [[ -L "$path" || ( -e "$path" && ! -d "$path" ) ]]; then
				candidates+=("$path")
				break
			fi
		done
	done < "$added_paths"

	if ((${#candidates[@]})); then
		ignored=$(git --literal-pathspecs ls-files --others --ignored --exclude-standard -- "${candidates[@]}")
		if [[ -n "$ignored" ]]; then
			printf '%s\n' "$ignored" >&2
			die "合并会覆盖本地忽略的文件，当前分支未更新。"
		fi
	fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

git worktree add --quiet --detach "$preview" "$head"
if ! git -C "$preview" -c rerere.enabled=false merge --no-commit --no-ff --no-autostash "$tag_object"; then
	git -C "$preview" diff --name-only --diff-filter=U >&2
	die "预合并失败，当前分支未更新。请检查以上冲突或错误。"
fi

tree=$(git -C "$preview" write-tree)
check_checkout
git read-tree --dry-run -m -u "$head" "$tree" ||
	die "合并会覆盖本地改动，当前分支未更新。请先处理以上文件。"
check_ignored_files

cat > "$message" <<EOF
arm64: Merge Linux ${tag#v} into the OK8MP branch

Integrate the upstream Linux release while retaining the board changes.

Verified the upstream release tag signature and checked the merge
against the current checkout.
EOF

if [[ -z ${GPG_TTY:-} && -t 0 ]]; then
	GPG_TTY=$(tty)
	export GPG_TTY
fi
git -C "$preview" -c gpg.format=openpgp commit -S -s -F "$message" ||
	die "合并提交签名或创建失败，当前分支未更新。"
candidate=$(git -C "$preview" rev-parse HEAD)
git -C "$preview" verify-commit "$candidate" ||
	die "合并提交签名验证失败，当前分支未更新。"

check_checkout
git merge --ff-only --no-autostash --no-overwrite-ignore "$candidate" ||
	die "无法更新当前分支，请检查以上 Git 错误。"
printf '已将 %s 合入 %s，合并提交 %s。\n' "$tag" "${branch#refs/heads/}" "${candidate:0:12}"
