#!/bin/bash
# make-patches.sh: swift-project/ 以下で行った変更 (新規ファイルを含む) を
# patches/ にパッチとして書き出す。
#
# 元のタグからの差分なので、fetch-sources.sh で別の場所に再現できる。
set -euo pipefail
source "$(dirname "$0")/env.sh"

mkdir -p "$CPU0_ROOT/patches"
for repo in llvm-project swift; do
  dir="$CPU0_ROOT/swift-project/$repo"
  # 新規ファイルも diff に含めるため、中身は登録せず「追加予定」とだけ印を付ける
  git -C "$dir" add --intent-to-add --all
  git -C "$dir" diff > "$CPU0_ROOT/patches/$repo.patch"
  echo "patches/$repo.patch: $(grep -c '^diff --git' "$CPU0_ROOT/patches/$repo.patch") files"
done
