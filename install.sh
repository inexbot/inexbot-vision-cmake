#!/bin/bash
set -e  # 遇到错误立即退出

# 需要安装的软件包列表
packages=(
    cmake
    g++-9
    pkg-config
    ninja-build
)

echo "========================================"
echo "🔧 开始检查并安装编译依赖..."
echo "========================================"

# 更新软件包索引
echo "📦 正在更新 apt 软件包索引..."
sudo apt update -y

# 检查并安装依赖
for pkg in "${packages[@]}"; do
    if dpkg -s "$pkg" &> /dev/null; then
        echo "✅ $pkg 已安装"
    else
        echo "⬇️ 正在安装 $pkg..."
        sudo apt install -y "$pkg"
    fi
done

echo "========================================"
echo "🎉 所有依赖已安装完成"
echo "========================================"