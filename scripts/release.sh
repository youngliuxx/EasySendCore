#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# EasySendCore Release Script (scripts/release.sh)
#
# Usage: bash scripts/release.sh <X.Y.Z>
# 1. Validates SemVer format, clean git working tree, and non-existing tag
# 2. Runs `swift test`
# 3. Updates EasySendCore.version in Sources/EasySendCore/EasySendCore.swift
# 4. Commits (if modified), creates annotated tag <X.Y.Z>, and pushes main + tags
# ==============================================================================

if [ "$#" -ne 1 ]; then
  echo "用法: bash scripts/release.sh <X.Y.Z>" >&2
  exit 1
fi

VERSION="$1"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "❌ [ERROR] 版本号必须符合 SemVer 格式 (X.Y.Z)，当前输入: $VERSION" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if [ -n "$(git status --porcelain)" ]; then
  echo "❌ [ERROR] Git 工作区不干净，请先提交或暂存当前变更。" >&2
  git status -s >&2
  exit 1
fi

if git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null; then
  echo "❌ [ERROR] Tag '$VERSION' 已存在。" >&2
  exit 1
fi

echo "🧪 运行单元测试 (swift test)..."
swift test

VERSION_FILE="Sources/EasySendCore/EasySendCore.swift"
if [ ! -f "$VERSION_FILE" ]; then
  echo "❌ [ERROR] 未找到版本文件: $VERSION_FILE" >&2
  exit 1
fi

echo "📝 更新 $VERSION_FILE -> $VERSION"
python3 - "$VERSION_FILE" "$VERSION" <<'PY'
import re, sys
path, version = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    content = f.read()
updated, count = re.subn(
    r'public static let version = "[^"]*"',
    f'public static let version = "{version}"',
    content,
    count=1,
)
if count != 1:
    raise SystemExit(f"未能定位 EasySendCore.version 声明于 {path}")
with open(path, "w", encoding="utf-8") as f:
    f.write(updated)
PY

if [ -n "$(git status --porcelain "$VERSION_FILE")" ]; then
  git add "$VERSION_FILE"
  git commit -m "release: v$VERSION"
fi

echo "🏷️  创建 annotated tag $VERSION..."
git tag -a "$VERSION" -m "Release v$VERSION"

echo "🚀 推送 main 与 tag $VERSION 到 origin..."
git push origin main --tags

echo ""
echo "✅ EasySendCore v$VERSION 发布完成！"
echo "👉 下一步：在闭源仓库 /Volumes/2TSSD/Repos/EasySend 执行："
echo "   bash scripts/sync-core.sh"
