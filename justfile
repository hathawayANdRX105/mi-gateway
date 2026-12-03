# Day-to-day commands for mi-gateway.
# Language choice: `just` — spaces and real shebang recipes.
# 本仓无数据库、无引擎开关、无前端：构建/测试/运行都只有数据面一条路径。

default:
    @just --list

# Build the data-plane binary (debug).
build:
    zig build

# Build a release binary.
build-release:
    zig build -Doptimize=ReleaseFast

# Run all unit tests (module-embedded + forward_stage + gateway_builder).
test:
    zig build test

# Run the data plane (GATEWAY_LISTEN overrides the port).
run *args:
    zig build run -- serve {{args}}

# Load the control-plane catalog once and print counts (no listener).
check:
    zig build run -- check

# Print the data-plane route scope.
routes:
    zig build run -- routes

# Check formatting (CI runs the same command).
fmt:
    zig fmt --check src tests build.zig

# Apply formatting.
fmt-fix:
    zig fmt src tests build.zig
