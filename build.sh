#!/usr/bin/env bash
set -euo pipefail

############################################################
# 说明：
# 1. 本脚本不会联网下载任何源码，只会检查本地 src 目录中的
#    已解压源码目录或压缩包。
# 2. 如果源码目录不存在，但检测到对应压缩包，则自动解压。
# 3. 如果源码目录已经存在，则不重复解压。
# 4. 每个库都可以通过布尔开关控制是否参与编译。
# 5. 可通过总开关控制是否删除已解压源码目录、是否清理旧构建产物。
# 6. 所有最终 SDK 的目标部署路径统一为 /opt 下的独立目录。
# 7. 本脚本支持将 ROOT_PATH/third_party 下的现成 SDK 或
#    已编译库一起打包进最终 SDK，例如：halcon、MVS 等。
# 8. 重要原则：
#    - 不依赖 /etc/ld.so.conf.d 全局注册 SDK 库
#    - 开发环境与运行环境分离
#    - HALCON thirdparty 不默认加入 LD_LIBRARY_PATH
############################################################

############################################################
# 一、脚本路径解析（兼容软链接）
############################################################
SCRIPT_SOURCE="${BASH_SOURCE[0]}"
echo "【信息】当前脚本入口路径: $SCRIPT_SOURCE"

while [ -h "$SCRIPT_SOURCE" ]; do
    SCRIPT_DIR="$(cd -P "$(dirname "$SCRIPT_SOURCE")" && pwd)"
    SCRIPT_SOURCE="$(readlink "$SCRIPT_SOURCE")"
    [[ "$SCRIPT_SOURCE" != /* ]] && SCRIPT_SOURCE="$SCRIPT_DIR/$SCRIPT_SOURCE"
done

SCRIPT_DIR="$(cd -P "$(dirname "$SCRIPT_SOURCE")" && pwd)"
ROOT_PATH="$SCRIPT_DIR"
echo "【信息】脚本真实所在目录 ROOT_PATH: $ROOT_PATH"

############################################################
# 二、基础路径配置
############################################################
SRC_DIR="$ROOT_PATH/src"
ARCHIVE_DIR="$ROOT_PATH/src_pkg"
TOOLS_DIR="$ROOT_PATH/tools"
DEPLOY_DIR="$ROOT_PATH/deploy"
THIRD_PARTY_DIR="$ROOT_PATH/third_party"

############################################################
# 三、版本配置
############################################################
CMAKE_VER=3.26.4

####################### PCL及其依赖项 #######################
PCL_VER=1.12.0
EIGEN_VER=3.3.9
QHULL_VER=2020.2
BOOST_VER=1.72.0
BOOST_VER_U=1_72_0
ZLIB_VER=1.2.13
LIBPNG_VER=1.6.43
LZ4_VER=1.9.4
FLANN_VER=1.9.2

##################### spdlog及其依赖项 #####################
FMT_VER=6.2.1
SPDLOG_VER=1.5.0

##################### OpenCV #####################
OPENCV_VER=4.2.0

############################################################
# 四、编译器与并行编译线程配置
############################################################
JOBS="$(nproc)"
CC_COMPILER="gcc-9"
CXX_COMPILER="g++-9"

############################################################
# 五、总控制开关
############################################################
CLEAN_EXTRACTED_SOURCES=false
CLEAN_BUILD_OUTPUTS=false

############################################################
# 六、各库编译开关
############################################################
BUILD_ZLIB=false
BUILD_LIBPNG=false
BUILD_EIGEN=false
BUILD_QHULL=false
BUILD_BOOST=false
BUILD_LZ4=false
BUILD_FLANN=false
BUILD_PCL=true

BUILD_FMT=false
BUILD_SPDLOG=false

BUILD_OPENCV=true

############################################################
# 七、外部扩展包打包开关
############################################################
PACKAGE_THIRD_PARTY=true

############################################################
# 八、环境脚本策略
############################################################
DEV_ENV_EXPORT_LD_LIBRARY_PATH=false
RUN_ENV_WITH_HALCON_THIRDPARTY=false

############################################################
# 九、运行时通用库隔离策略
############################################################
ISOLATE_COMMON_RUNTIME_LIBS=true

############################################################
# 十、输出目录配置
############################################################
OUT="$ROOT_PATH/inexbot_sdk_x64_build"
BUILD_DIR="$OUT/build"
DEPS_PREFIX="$OUT/deps"
PREFIX="$OUT/install"
PKG_DIR="$OUT/pkg"
SDK_BUNDLE_DIR="$OUT/sdk_bundle"

############################################################
# 十一、SDK 最终目标安装路径配置
############################################################
SDK_INSTALL_ROOT="/opt"
SDK_NAME="inexbot-sdk"
SDK_INSTALL_PREFIX="${SDK_INSTALL_ROOT}/${SDK_NAME}"
SDK_STAGE_DIR="$SDK_BUNDLE_DIR/$SDK_NAME"
SDK_THIRD_PARTY_STAGE_DIR="$SDK_STAGE_DIR/third_party"

############################################################
# 十二、CMake 工具路径配置
############################################################
CMAKE_DIR="$TOOLS_DIR/cmake-$CMAKE_VER"
CMAKE_BIN="$CMAKE_DIR/bin/cmake"

############################################################
# 十三、构建生成器
############################################################
if command -v ninja >/dev/null 2>&1; then
    CMAKE_GENERATOR="Ninja"
else
    CMAKE_GENERATOR="Unix Makefiles"
fi

PCL_GENERATOR="$CMAKE_GENERATOR"

############################################################
# 十四、日志输出函数
############################################################
log_info()  { echo "【信息】$*"; }
log_warn()  { echo "【警告】$*"; }
log_error() { echo "【错误】$*" >&2; }
log_ok()    { echo "【完成】$*"; }
log_skip()  { echo "【跳过】$*"; }

log_step() {
    echo
    echo "============================================================"
    echo "【步骤】$*"
    echo "============================================================"
}

############################################################
# 十五、布尔值判断函数
############################################################
is_true() {
    local v="${1:-false}"
    v="$(echo "$v" | tr '[:upper:]' '[:lower:]')"
    [ "$v" = "true" ]
}

############################################################
# 十六、检查命令是否存在
############################################################
require_cmd() {
    local cmd="$1"
    local tip="${2:-}"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_error "未找到命令：$cmd"
        [ -n "$tip" ] && log_error "$tip"
        exit 1
    fi
}

############################################################
# 十七、检查项目目录布局
############################################################
check_project_layout() {
    log_step "检查项目目录结构"

    mkdir -p \
        "$SRC_DIR" \
        "$ARCHIVE_DIR" \
        "$TOOLS_DIR" \
        "$DEPLOY_DIR" \
        "$THIRD_PARTY_DIR"

    log_ok "项目目录结构检查完成"
}

############################################################
# 十八、净化构建环境，避免 SDK 运行库污染系统工具
############################################################
sanitize_build_env() {
    log_step "净化构建环境"

    if [[ -n "${LD_LIBRARY_PATH:-}" ]]; then
        log_warn "检测到当前 LD_LIBRARY_PATH 非空：$LD_LIBRARY_PATH"
        log_warn "为避免 cmake/curl/git 等系统工具被污染，本次构建将清空 LD_LIBRARY_PATH"
    fi

    unset LD_LIBRARY_PATH || true
    hash -r || true

    log_ok "构建环境已净化"
}

############################################################
# 十九、查找压缩包
############################################################
find_archive() {
    local search_dir="$1"
    local base_name="$2"

    local candidates=(
        "$search_dir/${base_name}.tar.gz"
        "$search_dir/${base_name}.tgz"
        "$search_dir/${base_name}.tar.xz"
        "$search_dir/${base_name}.tar.bz2"
        "$search_dir/${base_name}.zip"
    )

    local f
    for f in "${candidates[@]}"; do
        if [ -f "$f" ]; then
            echo "$f"
            return 0
        fi
    done

    return 1
}

############################################################
# 二十、解压压缩包
############################################################
extract_archive() {
    local archive="$1"
    local dst_dir="$2"

    log_step "开始解压压缩包"
    log_info "压缩包路径：$archive"
    log_info "解压目标目录：$dst_dir"

    mkdir -p "$dst_dir"

    case "$archive" in
        *.tar.gz|*.tgz) tar -xzf "$archive" -C "$dst_dir" ;;
        *.tar.xz)       tar -xJf "$archive" -C "$dst_dir" ;;
        *.tar.bz2)      tar -xjf "$archive" -C "$dst_dir" ;;
        *.zip)
            require_cmd unzip "请先安装 unzip，例如：sudo apt-get install unzip"
            unzip -q "$archive" -d "$dst_dir"
            ;;
        *)
            log_error "不支持的压缩格式：$archive"
            exit 1
            ;;
    esac

    log_ok "压缩包解压完成：$archive"
}

############################################################
# 二十一、确保源码已准备好
############################################################
ensure_source_ready() {
    local display_name="$1"
    local base_name="$2"

    local source_dir="$SRC_DIR/$base_name"

    log_step "检查 ${display_name} 源码是否就绪"

    if [ -d "$source_dir" ]; then
        log_ok "${display_name} 源码目录已存在，跳过解压：$source_dir"
        return 0
    fi

    log_info "${display_name} 源码目录不存在，开始到压缩包目录检查本地压缩包"
    log_info "压缩包目录：$ARCHIVE_DIR"
    log_info "源码解压目录：$SRC_DIR"

    local archive
    if archive="$(find_archive "$ARCHIVE_DIR" "$base_name")"; then
        log_info "已找到 ${display_name} 压缩包：$archive"
        extract_archive "$archive" "$SRC_DIR"
    else
        log_error "${display_name} 既没有源码目录，也没有找到对应压缩包"
        log_error "期望源码目录：$source_dir"
        log_error "期望压缩包目录：$ARCHIVE_DIR"
        exit 2
    fi

    if [ ! -d "$source_dir" ]; then
        log_error "${display_name} 解压完成后，仍未发现源码目录：$source_dir"
        log_error "请检查压缩包内顶层目录名是否与脚本预期一致。"
        exit 2
    fi

    log_ok "${display_name} 源码已准备完成：$source_dir"
}

############################################################
# 二十二、按需删除已解压源码目录
############################################################
clean_extracted_sources_if_needed() {
    if ! is_true "$CLEAN_EXTRACTED_SOURCES"; then
        log_skip "未启用“删除已解压源码目录”开关，保留现有源码目录"
        return 0
    fi

    log_step "根据开关，删除已解压源码目录"

    local dirs_to_remove=(
        "$SRC_DIR/zlib-$ZLIB_VER"
        "$SRC_DIR/libpng-$LIBPNG_VER"
        "$SRC_DIR/eigen-$EIGEN_VER"
        "$SRC_DIR/qhull-$QHULL_VER"
        "$SRC_DIR/lz4-$LZ4_VER"
        "$SRC_DIR/flann-$FLANN_VER"
        "$SRC_DIR/fmt-$FMT_VER"
        "$SRC_DIR/spdlog-$SPDLOG_VER"
        "$SRC_DIR/boost_$BOOST_VER_U"
        "$SRC_DIR/pcl-pcl-$PCL_VER"
        "$SRC_DIR/opencv-$OPENCV_VER"
    )

    local d
    for d in "${dirs_to_remove[@]}"; do
        if [ -d "$d" ]; then
            log_info "删除源码目录：$d"
            rm -rf "$d"
        else
            log_info "源码目录不存在，无需删除：$d"
        fi
    done

    log_ok "已完成已解压源码目录清理"
}

############################################################
# 二十三、按需清理旧构建输出目录
############################################################
clean_build_outputs_if_needed() {
    if ! is_true "$CLEAN_BUILD_OUTPUTS"; then
        log_skip "未启用“清理旧构建输出”开关，保留历史构建目录"
        mkdir -p "$ARCHIVE_DIR" "$SRC_DIR" "$TOOLS_DIR" "$DEPLOY_DIR"
        return 0
    fi

    log_step "根据开关，清理旧构建输出目录"

    rm -rf \
        "$BUILD_DIR" \
        "$DEPS_PREFIX" \
        "$PREFIX" \
        "$PKG_DIR" \
        "$SDK_BUNDLE_DIR" \
        "$DEPLOY_DIR/${SDK_NAME}.tar.gz" 2>/dev/null || true

    mkdir -p "$ARCHIVE_DIR" "$SRC_DIR" "$TOOLS_DIR" "$DEPLOY_DIR"

    log_ok "旧构建输出目录清理完成"
}

############################################################
# 二十四、准备 CMake
############################################################
prepare_cmake() {
    log_step "检查并准备 CMake"

    mkdir -p "$TOOLS_DIR"

    if [ -x "$CMAKE_BIN" ]; then
        log_ok "已检测到可用的 CMake：$CMAKE_BIN"
        export PATH="$CMAKE_DIR/bin:$PATH"
        return 0
    fi

    log_info "未发现已解压的 CMake，开始检查本地压缩包"

    local cmake_base_linux="cmake-$CMAKE_VER-linux-x86_64"
    local archive=""

    if archive="$(find_archive "$TOOLS_DIR" "$cmake_base_linux")"; then
        log_info "找到 CMake 压缩包：$archive"
        extract_archive "$archive" "$TOOLS_DIR"

        if [ -d "$TOOLS_DIR/$cmake_base_linux" ] && [ ! -d "$CMAKE_DIR" ]; then
            mv "$TOOLS_DIR/$cmake_base_linux" "$CMAKE_DIR"
            log_info "已将 CMake 目录重命名为：$CMAKE_DIR"
        fi
    else
        log_error "未找到 CMake 已解压目录，也未找到对应压缩包"
        log_error "请提前准备 CMake 压缩包到目录：$TOOLS_DIR"
        exit 1
    fi

    if [ ! -x "$CMAKE_BIN" ]; then
        log_error "CMake 解压后仍未找到可执行文件：$CMAKE_BIN"
        exit 1
    fi

    export PATH="$CMAKE_DIR/bin:$PATH"
    log_ok "CMake 已准备完成：$CMAKE_BIN"
}

############################################################
# 二十五、自动联动构建开关
############################################################
resolve_build_switches() {
    if is_true "$BUILD_PCL"; then
        BUILD_ZLIB=true
        BUILD_LIBPNG=true
        BUILD_EIGEN=true
        BUILD_QHULL=true
        BUILD_BOOST=true
        BUILD_LZ4=true
        BUILD_FLANN=true
    fi

    if is_true "$BUILD_OPENCV"; then
        BUILD_ZLIB=true
        BUILD_LIBPNG=true
        BUILD_EIGEN=true
    fi

    if is_true "$BUILD_SPDLOG"; then
        BUILD_FMT=true
    fi
}

############################################################
# 二十六、通用 CMake 构建函数
############################################################
build_cmake() {
    local name="$1"
    local src="$2"
    shift 2 || true

    log_step "开始编译 ${name}"

    mkdir -p "$BUILD_DIR/$name"
    cd "$BUILD_DIR/$name"

    log_info "源码目录：$src"
    log_info "构建目录：$BUILD_DIR/$name"
    log_info "安装目录：$DEPS_PREFIX"

    "$CMAKE_BIN" -G "$CMAKE_GENERATOR" "$src" \
        -DCMAKE_INSTALL_PREFIX="$DEPS_PREFIX" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DBUILD_SHARED_LIBS=ON \
        -DCMAKE_C_COMPILER="$CC_COMPILER" \
        -DCMAKE_CXX_COMPILER="$CXX_COMPILER" \
        -DCMAKE_INSTALL_RPATH="\$ORIGIN;\$ORIGIN/../lib;\$ORIGIN/../runtime/compat" \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=OFF \
        -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=TRUE \
        -DCMAKE_PREFIX_PATH="$DEPS_PREFIX" \
        -DCMAKE_FIND_ROOT_PATH="$DEPS_PREFIX" \
        -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER \
        -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY \
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY \
        "$@"

    "$CMAKE_BIN" --build . -j"$JOBS"
    "$CMAKE_BIN" --install .

    log_ok "${name} 编译并安装完成"
}

############################################################
# 二十七、检查基础环境
############################################################
check_environment() {
    log_step "检查基础编译环境"

    require_cmd "$CC_COMPILER" "请先安装 GCC，例如：sudo apt-get install gcc-9"
    require_cmd "$CXX_COMPILER" "请先安装 G++，例如：sudo apt-get install g++-9"
    require_cmd tar "缺少 tar 命令，请先安装系统基础工具"
    require_cmd make "缺少 make 命令，请先安装 build-essential"
    require_cmd sed "缺少 sed 命令，请先安装系统基础工具"
    require_cmd find "缺少 find 命令，请先安装 findutils"

    export CC="$CC_COMPILER"
    export CXX="$CXX_COMPILER"
    export PKG_CONFIG_PATH="$DEPS_PREFIX/lib/pkgconfig:$DEPS_PREFIX/share/pkgconfig:${PKG_CONFIG_PATH:-}"

    log_info "C 编译器：$CC"
    log_info "C++ 编译器：$CXX"
    log_info "并行编译线程数：$JOBS"
    log_info "统一构建生成器：$CMAKE_GENERATOR"

    log_ok "基础编译环境检查通过"
}

############################################################
# 二十八、按编译开关检查并准备源码
############################################################
prepare_sources() {
    log_step "按编译开关检查源码目录或压缩包，并在必要时自动解压"

    mkdir -p "$ARCHIVE_DIR" "$SRC_DIR"

    if is_true "$BUILD_ZLIB";    then ensure_source_ready "zlib" "zlib-$ZLIB_VER";               else log_skip "zlib 已设置为不编译"; fi
    if is_true "$BUILD_LIBPNG";  then ensure_source_ready "libpng" "libpng-$LIBPNG_VER";        else log_skip "libpng 已设置为不编译"; fi
    if is_true "$BUILD_EIGEN";   then ensure_source_ready "eigen" "eigen-$EIGEN_VER";           else log_skip "eigen 已设置为不编译"; fi
    if is_true "$BUILD_QHULL";   then ensure_source_ready "qhull" "qhull-$QHULL_VER";           else log_skip "qhull 已设置为不编译"; fi
    if is_true "$BUILD_LZ4";     then ensure_source_ready "lz4" "lz4-$LZ4_VER";                 else log_skip "lz4 已设置为不编译"; fi
    if is_true "$BUILD_FLANN";   then ensure_source_ready "flann" "flann-$FLANN_VER";           else log_skip "flann 已设置为不编译"; fi
    if is_true "$BUILD_FMT";     then ensure_source_ready "fmt" "fmt-$FMT_VER";                 else log_skip "fmt 已设置为不编译"; fi
    if is_true "$BUILD_SPDLOG";  then ensure_source_ready "spdlog" "spdlog-$SPDLOG_VER";        else log_skip "spdlog 已设置为不编译"; fi
    if is_true "$BUILD_BOOST";   then ensure_source_ready "boost" "boost_$BOOST_VER_U";         else log_skip "boost 已设置为不编译"; fi
    if is_true "$BUILD_OPENCV";  then ensure_source_ready "OpenCV" "opencv-$OPENCV_VER";        else log_skip "OpenCV 已设置为不编译"; fi
    if is_true "$BUILD_PCL";     then ensure_source_ready "PCL" "pcl-pcl-$PCL_VER";             else log_skip "PCL 已设置为不编译"; fi

    log_ok "源码准备阶段完成"
}

############################################################
# 二十九、构建各依赖库
############################################################
build_all_dependencies() {
    log_step "开始构建所有已启用的依赖库"

    if is_true "$BUILD_ZLIB"; then
        build_cmake "zlib" "$SRC_DIR/zlib-$ZLIB_VER"
    else
        log_skip "跳过 zlib 编译"
    fi

    if is_true "$BUILD_LIBPNG"; then
        build_cmake "libpng" "$SRC_DIR/libpng-$LIBPNG_VER" \
            -DZLIB_INCLUDE_DIR="$DEPS_PREFIX/include" \
            -DZLIB_LIBRARY="$DEPS_PREFIX/lib/libz.so" \
            -DPNG_SHARED=ON \
            -DPNG_STATIC=OFF \
            -DPNG_TESTS=OFF \
            -DPNG_EXECUTABLES=OFF \
            -DPNG_TOOLS=OFF
    else
        log_skip "跳过 libpng 编译"
    fi

    if is_true "$BUILD_EIGEN"; then
        build_cmake "eigen" "$SRC_DIR/eigen-$EIGEN_VER"
    else
        log_skip "跳过 eigen 编译"
    fi

    if is_true "$BUILD_QHULL"; then
        build_cmake "qhull" "$SRC_DIR/qhull-$QHULL_VER" \
            -DBUILD_SHARED_LIBS=ON
    else
        log_skip "跳过 qhull 编译"
    fi

    if is_true "$BUILD_BOOST"; then
        log_step "开始编译 Boost $BOOST_VER"

        cd "$SRC_DIR/boost_$BOOST_VER_U"

        log_info "生成 Boost 的 user-config.jam"
        echo "using gcc : 9 : /usr/bin/g++-9 ;" > user-config.jam

        log_info "执行 bootstrap.sh"
        ./bootstrap.sh --with-toolset=gcc --prefix="$DEPS_PREFIX"

        log_info "执行 b2 编译并安装 Boost"
        ./b2 -j"$JOBS" \
            --user-config=./user-config.jam \
            toolset=gcc-9 \
            threading=multi \
            link=shared \
            runtime-link=shared \
            variant=release \
            address-model=64 \
            cxxflags="-std=c++11 -fPIC -pthread -fpermissive" \
            linkflags="-pthread" \
            --prefix="$DEPS_PREFIX" \
            --with-system \
            --with-filesystem \
            --with-thread \
            --with-date_time \
            --with-chrono \
            --with-iostreams \
            --with-serialization \
            install

        log_ok "Boost 编译并安装完成"
    else
        log_skip "跳过 Boost 编译"
    fi

    if is_true "$BUILD_LZ4"; then
        log_step "开始编译 LZ4 $LZ4_VER"

        cd "$SRC_DIR/lz4-$LZ4_VER/lib"
        make -j"$JOBS" CC="$CC_COMPILER" CFLAGS="-fPIC"
        make install PREFIX="$DEPS_PREFIX"

        log_ok "LZ4 编译并安装完成"
    else
        log_skip "跳过 LZ4 编译"
    fi

    if is_true "$BUILD_FLANN"; then
        build_cmake "flann" "$SRC_DIR/flann-$FLANN_VER" \
            -DBUILD_SHARED_LIBS=ON \
            -DBUILD_C_BINDINGS=ON \
            -DBUILD_TESTS=OFF \
            -DBUILD_EXAMPLES=OFF \
            -DBUILD_PYTHON_BINDINGS=OFF \
            -DLZ4_INCLUDE_DIR="$DEPS_PREFIX/include" \
            -DLZ4_LIBRARY="$DEPS_PREFIX/lib/liblz4.so"
    else
        log_skip "跳过 FLANN 编译"
    fi

    if is_true "$BUILD_FMT"; then
        build_cmake "fmt" "$SRC_DIR/fmt-$FMT_VER" \
            -DBUILD_SHARED_LIBS=ON \
            -DFMT_DOC=OFF \
            -DFMT_TEST=OFF \
            -DFMT_FUZZ=OFF
    else
        log_skip "跳过 fmt 编译"
    fi

    if is_true "$BUILD_SPDLOG"; then
        build_cmake "spdlog" "$SRC_DIR/spdlog-$SPDLOG_VER" \
            -DBUILD_SHARED_LIBS=ON \
            -DSPDLOG_BUILD_SHARED=ON \
            -DSPDLOG_BUILD_EXAMPLE=OFF \
            -DSPDLOG_BUILD_EXAMPLE_HO=OFF \
            -DSPDLOG_BUILD_TESTS=OFF \
            -DSPDLOG_BUILD_TESTS_HO=OFF \
            -DSPDLOG_BUILD_BENCH=OFF \
            -DSPDLOG_FMT_EXTERNAL=ON \
            -DFMT_DIR="$DEPS_PREFIX/lib/cmake/fmt" \
            -DCMAKE_PREFIX_PATH="$DEPS_PREFIX"
    else
        log_skip "跳过 spdlog 编译"
    fi

    log_ok "依赖库构建阶段完成"
}

############################################################
# 三十、构建 OpenCV（轻量化配置）
############################################################
build_opencv_if_enabled() {
    if ! is_true "$BUILD_OPENCV"; then
        log_skip "OpenCV 已设置为不编译，跳过 OpenCV 构建"
        return 0
    fi

    log_step "开始编译 OpenCV $OPENCV_VER（轻量化配置）"

    mkdir -p "$BUILD_DIR/opencv"
    cd "$BUILD_DIR/opencv"

    log_info "OpenCV 源码目录：$SRC_DIR/opencv-$OPENCV_VER"
    log_info "OpenCV 构建目录：$BUILD_DIR/opencv"
    log_info "OpenCV 安装目录：$PREFIX"

    "$CMAKE_BIN" -G "$CMAKE_GENERATOR" "$SRC_DIR/opencv-$OPENCV_VER" \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DCMAKE_C_COMPILER="$CC_COMPILER" \
        -DCMAKE_CXX_COMPILER="$CXX_COMPILER" \
        -DCMAKE_CXX_STANDARD=11 \
        -DCMAKE_CXX_STANDARD_REQUIRED=ON \
        -DCMAKE_INSTALL_RPATH="\$ORIGIN;\$ORIGIN/../lib;\$ORIGIN/../runtime/compat" \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=OFF \
        -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=TRUE \
        -DCMAKE_PREFIX_PATH="$DEPS_PREFIX" \
        -DCMAKE_FIND_ROOT_PATH="$DEPS_PREFIX" \
        -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER \
        -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY \
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY \
        -DBUILD_SHARED_LIBS=ON \
        -DBUILD_LIST=core,imgproc,imgcodecs \
        -DBUILD_TESTS=OFF \
        -DBUILD_PERF_TESTS=OFF \
        -DBUILD_EXAMPLES=OFF \
        -DBUILD_opencv_apps=OFF \
        -DBUILD_JAVA=OFF \
        -DBUILD_PROTOBUF=OFF \
        -DBUILD_PACKAGE=OFF \
        -DBUILD_DOCS=OFF \
        -DBUILD_WITH_DEBUG_INFO=OFF \
        -DBUILD_OPENEXR=OFF \
        -DBUILD_JASPER=OFF \
        -DBUILD_JPEG=OFF \
        -DBUILD_PNG=OFF \
        -DBUILD_TIFF=OFF \
        -DBUILD_WEBP=OFF \
        -DBUILD_ZLIB=OFF \
        -DWITH_1394=OFF \
        -DWITH_ADE=OFF \
        -DWITH_CUDA=OFF \
        -DWITH_CUFFT=OFF \
        -DWITH_CUBLAS=OFF \
        -DWITH_EIGEN=ON \
        -DEIGEN_INCLUDE_PATH="$DEPS_PREFIX/include/eigen3" \
        -DWITH_FFMPEG=OFF \
        -DWITH_GSTREAMER=OFF \
        -DWITH_GTK=OFF \
        -DWITH_IPP=OFF \
        -DWITH_ITT=OFF \
        -DWITH_JASPER=OFF \
        -DWITH_JPEG=OFF \
        -DWITH_LAPACK=OFF \
        -DWITH_OPENCL=OFF \
        -DWITH_OPENCLAMDBLAS=OFF \
        -DWITH_OPENCLAMDFFT=OFF \
        -DWITH_OPENEXR=OFF \
        -DWITH_OPENGL=OFF \
        -DWITH_OPENJPEG=OFF \
        -DWITH_PNG=ON \
        -DPNG_PNG_INCLUDE_DIR="$DEPS_PREFIX/include" \
        -DPNG_LIBRARY="$DEPS_PREFIX/lib/libpng.so" \
        -DWITH_PROTOBUF=OFF \
        -DWITH_QT=OFF \
        -DWITH_TBB=OFF \
        -DWITH_TIFF=OFF \
        -DWITH_V4L=OFF \
        -DWITH_VTK=OFF \
        -DWITH_WEBP=OFF \
        -DZLIB_INCLUDE_DIR="$DEPS_PREFIX/include" \
        -DZLIB_LIBRARY="$DEPS_PREFIX/lib/libz.so"

    "$CMAKE_BIN" --build . -j"$JOBS"
    "$CMAKE_BIN" --install .

    log_ok "OpenCV 编译并安装完成"
}

############################################################
# 三十一、构建 PCL
############################################################
build_pcl_if_enabled() {
    if ! is_true "$BUILD_PCL"; then
        log_skip "PCL 已设置为不编译，跳过 PCL 构建"
        return 0
    fi

    log_step "开始编译 PCL $PCL_VER"

    export BOOST_INCLUDEDIR="$DEPS_PREFIX/include"
    export BOOST_LIBRARYDIR="$DEPS_PREFIX/lib"

    mkdir -p "$BUILD_DIR/pcl"
    cd "$BUILD_DIR/pcl"

    log_info "PCL 源码目录：$SRC_DIR/pcl-pcl-$PCL_VER"
    log_info "PCL 构建目录：$BUILD_DIR/pcl"
    log_info "PCL 安装目录：$PREFIX"

    "$CMAKE_BIN" -G "$PCL_GENERATOR" "$SRC_DIR/pcl-pcl-$PCL_VER" \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_CXX_STANDARD=11 \
        -DCMAKE_CXX_STANDARD_REQUIRED=ON \
        -DCMAKE_C_COMPILER="$CC_COMPILER" \
        -DCMAKE_CXX_COMPILER="$CXX_COMPILER" \
        -DCMAKE_INSTALL_RPATH="\$ORIGIN;\$ORIGIN/../lib;\$ORIGIN/../runtime/compat" \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=OFF \
        -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=TRUE \
        -DBUILD_examples=OFF \
        -DBUILD_tools=OFF \
        -DBUILD_visualization=OFF \
        -DWITH_QHULL=ON \
        -DWITH_PNG=ON \
        -DWITH_VTK=OFF \
        -DWITH_QT=OFF \
        -DWITH_OPENGL=OFF \
        -DWITH_OPENNI=OFF \
        -DWITH_OPENNI2=OFF \
        -DBUILD_OPENNI_GRABBER=OFF \
        -DBUILD_OPENNI2_GRABBER=OFF \
        -DEIGEN_INCLUDE_DIR="$DEPS_PREFIX/include/eigen3" \
        -DFLANN_INCLUDE_DIR="$DEPS_PREFIX/include" \
        -DFLANN_LIBRARY="$DEPS_PREFIX/lib/libflann.so" \
        -DFLANN_ROOT="$DEPS_PREFIX" \
        -DFLANN_DIR="$DEPS_PREFIX/lib/cmake/flann" \
        -DBOOST_ROOT="$DEPS_PREFIX" \
        -DBoost_NO_SYSTEM_PATHS=ON \
        -DLZ4_INCLUDE_DIR="$DEPS_PREFIX/include" \
        -DLZ4_LIBRARY="$DEPS_PREFIX/lib/liblz4.so" \
        -DLZ4_DIR="$DEPS_PREFIX/lib/cmake/lz4" \
        -DCMAKE_PREFIX_PATH="$DEPS_PREFIX" \
        -DCMAKE_FIND_ROOT_PATH="$DEPS_PREFIX" \
        -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER \
        -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY \
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY

    "$CMAKE_BIN" --build . -j"$JOBS"
    "$CMAKE_BIN" --install .

    log_ok "PCL 编译并安装完成"
}

############################################################
# 三十二、谨慎修正安装后 CMake 配置文件中的绝对路径
############################################################
fix_installed_cmake_paths() {
    log_step "修正安装结果中的 CMake 配置路径"

    if [ ! -d "$PREFIX" ] && [ ! -d "$DEPS_PREFIX" ]; then
        log_warn "未发现 PREFIX 或 DEPS_PREFIX 目录，跳过路径修正"
        return 0
    fi

    local cmake_files_list
    cmake_files_list="$(mktemp)"

    log_info "依赖安装目录原路径：$DEPS_PREFIX"
    log_info "主安装目录原路径：$PREFIX"
    log_info "目标 SDK 安装路径：$SDK_INSTALL_PREFIX"

    {
        [ -d "$PREFIX" ] && find "$PREFIX" -type f \( -name '*Config.cmake' -o -name '*Targets.cmake' -o -name '*.cmake' \)
        [ -d "$DEPS_PREFIX" ] && find "$DEPS_PREFIX" -type f \( -name '*Config.cmake' -o -name '*Targets.cmake' -o -name '*.cmake' \)
    } | sort -u > "$cmake_files_list"

    if [ ! -s "$cmake_files_list" ]; then
        log_warn "未找到任何 .cmake 文件，跳过路径修正"
        rm -f "$cmake_files_list"
        return 0
    fi

    log_info "开始逐个修正 .cmake 文件中的绝对路径"

    while IFS= read -r cmake_file; do
        [ -f "$cmake_file" ] || continue

        if grep -q "$DEPS_PREFIX\|$PREFIX" "$cmake_file" 2>/dev/null; then
            log_info "正在修正文件：$cmake_file"
            sed -i "s|$DEPS_PREFIX|$SDK_INSTALL_PREFIX|g" "$cmake_file" 2>/dev/null || true
            sed -i "s|$PREFIX|$SDK_INSTALL_PREFIX|g" "$cmake_file" 2>/dev/null || true
        fi
    done < "$cmake_files_list"

    rm -f "$cmake_files_list"

    log_ok "CMake 配置路径修正完成"
}

############################################################
# 三十三、将 ROOT_PATH/third_party 下的外部扩展包打入 SDK
############################################################
package_external_third_party() {
    if ! is_true "$PACKAGE_THIRD_PARTY"; then
        log_skip "未启用 third_party 扩展包打包"
        return 0
    fi

    log_step "开始整理 ROOT_PATH/third_party 下的外部扩展包"

    if [ ! -d "$THIRD_PARTY_DIR" ]; then
        log_warn "未发现 third_party 目录，跳过外部扩展包打包：$THIRD_PARTY_DIR"
        return 0
    fi

    mkdir -p "$SDK_THIRD_PARTY_STAGE_DIR"

    if [ -z "$(find "$THIRD_PARTY_DIR" -mindepth 1 -maxdepth 1 2>/dev/null)" ]; then
        log_warn "third_party 目录为空，跳过外部扩展包打包：$THIRD_PARTY_DIR"
        return 0
    fi

    log_info "复制 third_party 内容：$THIRD_PARTY_DIR -> $SDK_THIRD_PARTY_STAGE_DIR"
    cp -a "$THIRD_PARTY_DIR"/. "$SDK_THIRD_PARTY_STAGE_DIR"/

    log_ok "外部扩展包打包完成"
}

############################################################
# 三十四、迁移通用运行时库到私有目录，降低污染风险
############################################################
relocate_common_runtime_libs() {
    if ! is_true "$ISOLATE_COMMON_RUNTIME_LIBS"; then
        log_skip "未启用通用运行时库隔离策略"
        return 0
    fi

    log_step "整理通用运行时库到私有目录"

    local sdk_lib_dir="$SDK_STAGE_DIR/lib"
    local compat_dir="$SDK_STAGE_DIR/runtime/compat"

    if [ ! -d "$sdk_lib_dir" ]; then
        log_warn "未发现 SDK lib 目录，跳过运行时库整理"
        return 0
    fi

    mkdir -p "$compat_dir"

    local moved_any=0
    local patterns=(
        "libz.so*"
        "liblz4.so*"
        "libpng*.so*"
        "libssl.so*"
        "libcrypto.so*"
        "libcurl.so*"
        "libbz2.so*"
        "libxml2.so*"
    )

    local pattern
    for pattern in "${patterns[@]}"; do
        while IFS= read -r f; do
            [ -e "$f" ] || continue
            log_info "迁移库到私有目录：$(basename "$f")"
            mv -f "$f" "$compat_dir/"
            moved_any=1
        done < <(find "$sdk_lib_dir" -maxdepth 1 -type f -name "$pattern" 2>/dev/null || true)
    done

    if [ "$moved_any" -eq 0 ]; then
        log_info "未发现需要迁移的通用运行时库"
    else
        log_ok "通用运行时库已迁移到：$compat_dir"
    fi
}

############################################################
# 三十五、生成 SDK 开发环境脚本
############################################################
generate_sdk_env_script() {
    log_step "生成 SDK 开发环境脚本"

    mkdir -p "$SDK_STAGE_DIR"

    local env_file="$SDK_STAGE_DIR/set_env.sh"

    cat > "$env_file" <<EOF
#!/usr/bin/env bash

# Inexbot SDK 开发环境脚本
# 使用方式：
#   source ${SDK_INSTALL_PREFIX}/set_env.sh
#
# 说明：
# 1. 本脚本用于开发/编译，不默认设置 LD_LIBRARY_PATH
# 2. 这样可以避免污染 cmake/git/curl/apt 等系统工具
# 3. 如需运行 SDK 程序，请使用 run_env.sh

export INEXBOT_SDK_ROOT="${SDK_INSTALL_PREFIX}"

export PATH="\${INEXBOT_SDK_ROOT}/bin:\${PATH}"
export PKG_CONFIG_PATH="\${INEXBOT_SDK_ROOT}/lib/pkgconfig:\${INEXBOT_SDK_ROOT}/share/pkgconfig:\${PKG_CONFIG_PATH:-}"
export CMAKE_PREFIX_PATH="\${INEXBOT_SDK_ROOT}:\${CMAKE_PREFIX_PATH:-}"
export CPATH="\${INEXBOT_SDK_ROOT}/include:\${CPATH:-}"

if [ -d "\${INEXBOT_SDK_ROOT}/third_party/halcon" ]; then
    export HALCONROOT="\${INEXBOT_SDK_ROOT}/third_party/halcon"
fi

if [ -d "\${INEXBOT_SDK_ROOT}/third_party/MVS" ]; then
    export MVS_ROOT="\${INEXBOT_SDK_ROOT}/third_party/MVS"
fi

echo "已加载 Inexbot SDK 开发环境：\${INEXBOT_SDK_ROOT}"
echo "注意：本脚本不会设置 LD_LIBRARY_PATH。"
echo "如需运行依赖 HALCON/MVS 的程序，请 source \${INEXBOT_SDK_ROOT}/run_env.sh"
EOF

    chmod +x "$env_file"
    log_ok "SDK 开发环境脚本生成完成：$env_file"
}

############################################################
# 三十六、生成 SDK 运行环境脚本
############################################################
generate_sdk_run_env_script() {
    log_step "生成 SDK 运行环境脚本"

    mkdir -p "$SDK_STAGE_DIR"

    local env_file="$SDK_STAGE_DIR/run_env.sh"
    local halcon_thirdparty_block=""

    if is_true "$RUN_ENV_WITH_HALCON_THIRDPARTY"; then
        halcon_thirdparty_block='
    [ -d "${HALCONROOT}/lib/x64-linux/thirdparty" ] && export LD_LIBRARY_PATH="${HALCONROOT}/lib/x64-linux/thirdparty:${LD_LIBRARY_PATH:-}"'
    fi

    cat > "$env_file" <<EOF
#!/usr/bin/env bash

# Inexbot SDK 运行环境脚本
# 使用方式：
#   source ${SDK_INSTALL_PREFIX}/run_env.sh
#
# 说明：
# 1. 本脚本建议仅在运行 SDK 相关程序前使用
# 2. 不建议 source 后再运行 cmake/git/curl/apt 等系统工具
# 3. 默认不加入 HALCON thirdparty，避免污染系统依赖链

export INEXBOT_SDK_ROOT="${SDK_INSTALL_PREFIX}"

export PATH="\${INEXBOT_SDK_ROOT}/bin:\${PATH}"
export LD_LIBRARY_PATH="\${INEXBOT_SDK_ROOT}/lib:\${INEXBOT_SDK_ROOT}/runtime/compat:\${LD_LIBRARY_PATH:-}"
export PKG_CONFIG_PATH="\${INEXBOT_SDK_ROOT}/lib/pkgconfig:\${INEXBOT_SDK_ROOT}/share/pkgconfig:\${PKG_CONFIG_PATH:-}"
export CMAKE_PREFIX_PATH="\${INEXBOT_SDK_ROOT}:\${CMAKE_PREFIX_PATH:-}"

if [ -d "\${INEXBOT_SDK_ROOT}/third_party/halcon" ]; then
    export HALCONROOT="\${INEXBOT_SDK_ROOT}/third_party/halcon"
    export PATH="\${HALCONROOT}/bin:\${PATH}"
    [ -d "\${HALCONROOT}/lib" ] && export LD_LIBRARY_PATH="\${HALCONROOT}/lib:\${LD_LIBRARY_PATH:-}"
    [ -d "\${HALCONROOT}/lib/x64-linux" ] && export LD_LIBRARY_PATH="\${HALCONROOT}/lib/x64-linux:\${LD_LIBRARY_PATH:-}"${halcon_thirdparty_block}
fi

if [ -d "\${INEXBOT_SDK_ROOT}/third_party/MVS" ]; then
    export MVS_ROOT="\${INEXBOT_SDK_ROOT}/third_party/MVS"
    export PATH="\${MVS_ROOT}/bin:\${PATH}"
    [ -d "\${MVS_ROOT}/lib" ] && export LD_LIBRARY_PATH="\${MVS_ROOT}/lib:\${LD_LIBRARY_PATH:-}"
    [ -d "\${MVS_ROOT}/lib/64" ] && export LD_LIBRARY_PATH="\${MVS_ROOT}/lib/64:\${LD_LIBRARY_PATH:-}"
fi

echo "已加载 Inexbot SDK 运行环境：\${INEXBOT_SDK_ROOT}"
echo "注意：本脚本不建议用于 cmake/make/git/apt 等系统工具环境。"
EOF

    chmod +x "$env_file"
    log_ok "SDK 运行环境脚本生成完成：$env_file"
}

############################################################
# 三十七、打包最终 SDK
############################################################
package_result() {
    log_step "开始整理并打包最终 SDK"

    rm -rf "$PKG_DIR" "$SDK_BUNDLE_DIR"
    mkdir -p "$PKG_DIR" "$SDK_STAGE_DIR"

    if [ -d "$PREFIX" ]; then
        log_info "复制主安装结果：$PREFIX -> $PKG_DIR"
        cp -a "$PREFIX"/* "$PKG_DIR/" 2>/dev/null || true
    else
        log_warn "主安装目录不存在，可能未执行主库编译：$PREFIX"
    fi

    if [ -d "$DEPS_PREFIX" ]; then
        log_info "复制依赖安装结果：$DEPS_PREFIX -> $PKG_DIR"
        cp -a "$DEPS_PREFIX"/* "$PKG_DIR/" 2>/dev/null || true
    else
        log_warn "依赖安装目录不存在：$DEPS_PREFIX"
    fi

    log_info "将整理好的主库与依赖复制到 SDK 目录：$SDK_STAGE_DIR"
    cp -a "$PKG_DIR"/* "$SDK_STAGE_DIR/" 2>/dev/null || true

    package_external_third_party
    relocate_common_runtime_libs
    generate_sdk_env_script
    generate_sdk_run_env_script

    mkdir -p "$DEPLOY_DIR"
    local final_pkg="$DEPLOY_DIR/${SDK_NAME}.tar.gz"

    log_info "开始生成压缩包：$final_pkg"
    tar czf "$final_pkg" -C "$SDK_BUNDLE_DIR" "$SDK_NAME"

    log_ok "SDK 打包完成：$final_pkg"
    echo
    echo "【提示】目标机推荐安装方式："
    echo "sudo tar -xzf $(basename "$final_pkg") -C ${SDK_INSTALL_ROOT}"
    echo
    echo "【提示】安装完成后的 SDK 路径："
    echo "${SDK_INSTALL_PREFIX}"
    echo
    echo "【提示】开发/编译时使用："
    echo "source ${SDK_INSTALL_PREFIX}/set_env.sh"
    echo
    echo "【提示】运行 SDK 程序时使用："
    echo "source ${SDK_INSTALL_PREFIX}/run_env.sh"
    echo
    echo "【重要】不要再把 SDK 路径写入 /etc/ld.so.conf.d"
}

############################################################
# 三十八、输出当前配置摘要
############################################################
print_config_summary() {
    log_step "当前构建配置摘要"

    cat <<EOF
ROOT_PATH                     = $ROOT_PATH
SRC_DIR                       = $SRC_DIR
ARCHIVE_DIR                   = $ARCHIVE_DIR
TOOLS_DIR                     = $TOOLS_DIR
DEPLOY_DIR                    = $DEPLOY_DIR
THIRD_PARTY_DIR               = $THIRD_PARTY_DIR

OUT                           = $OUT
BUILD_DIR                     = $BUILD_DIR
DEPS_PREFIX                   = $DEPS_PREFIX
PREFIX                        = $PREFIX
PKG_DIR                       = $PKG_DIR
SDK_BUNDLE_DIR                = $SDK_BUNDLE_DIR
SDK_STAGE_DIR                 = $SDK_STAGE_DIR
SDK_THIRD_PARTY_STAGE_DIR     = $SDK_THIRD_PARTY_STAGE_DIR

SDK_INSTALL_ROOT              = $SDK_INSTALL_ROOT
SDK_NAME                      = $SDK_NAME
SDK_INSTALL_PREFIX            = $SDK_INSTALL_PREFIX

CC_COMPILER                   = $CC_COMPILER
CXX_COMPILER                  = $CXX_COMPILER
JOBS                          = $JOBS
CMAKE_GENERATOR               = $CMAKE_GENERATOR
PCL_GENERATOR                 = $PCL_GENERATOR

CLEAN_EXTRACTED_SOURCES       = $CLEAN_EXTRACTED_SOURCES
CLEAN_BUILD_OUTPUTS           = $CLEAN_BUILD_OUTPUTS
PACKAGE_THIRD_PARTY           = $PACKAGE_THIRD_PARTY
DEV_ENV_EXPORT_LD_LIBRARY_PATH= $DEV_ENV_EXPORT_LD_LIBRARY_PATH
RUN_ENV_WITH_HALCON_THIRDPARTY= $RUN_ENV_WITH_HALCON_THIRDPARTY
ISOLATE_COMMON_RUNTIME_LIBS   = $ISOLATE_COMMON_RUNTIME_LIBS

BUILD_ZLIB                    = $BUILD_ZLIB
BUILD_LIBPNG                  = $BUILD_LIBPNG
BUILD_EIGEN                   = $BUILD_EIGEN
BUILD_QHULL                   = $BUILD_QHULL
BUILD_BOOST                   = $BUILD_BOOST
BUILD_LZ4                     = $BUILD_LZ4
BUILD_FLANN                   = $BUILD_FLANN
BUILD_PCL                     = $BUILD_PCL
BUILD_FMT                     = $BUILD_FMT
BUILD_SPDLOG                  = $BUILD_SPDLOG
BUILD_OPENCV                  = $BUILD_OPENCV

CMAKE_VER                     = $CMAKE_VER
PCL_VER                       = $PCL_VER
EIGEN_VER                     = $EIGEN_VER
QHULL_VER                     = $QHULL_VER
BOOST_VER                     = $BOOST_VER
BOOST_VER_U                   = $BOOST_VER_U
ZLIB_VER                      = $ZLIB_VER
LIBPNG_VER                    = $LIBPNG_VER
LZ4_VER                       = $LZ4_VER
FLANN_VER                     = $FLANN_VER
FMT_VER                       = $FMT_VER
SPDLOG_VER                    = $SPDLOG_VER
OPENCV_VER                    = $OPENCV_VER
EOF

    log_ok "配置摘要输出完成"
}

############################################################
# 三十九、主流程
############################################################
main() {
    check_project_layout
    sanitize_build_env
    resolve_build_switches
    print_config_summary
    check_environment
    clean_extracted_sources_if_needed
    clean_build_outputs_if_needed
    prepare_cmake
    prepare_sources
    build_all_dependencies
    build_opencv_if_enabled
    build_pcl_if_enabled
    fix_installed_cmake_paths
    package_result

    echo
    log_ok "全部流程执行完成"
}

main "$@"