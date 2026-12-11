# cmake toolchain: static x86_64 Linux executables against the Swift Static Linux SDK's
# musl and libc++, with the Swift container's clang (tools/linux/build.sh sets BLINK_SDK).
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR x86_64)
set(SDK $ENV{BLINK_SDK})
set(CMAKE_SYSROOT ${SDK})
set(CMAKE_C_COMPILER clang)
set(CMAKE_CXX_COMPILER clang++)
set(CMAKE_C_COMPILER_TARGET x86_64-unknown-linux-musl)
set(CMAKE_CXX_COMPILER_TARGET x86_64-unknown-linux-musl)
# musl-compat: a stub execinfo.h (musl has no glibc backtraces).
set(common "-resource-dir ${SDK}/usr/lib/swift/clang -isystem ${CMAKE_CURRENT_LIST_DIR}/musl-compat -ffunction-sections -fdata-sections")
set(CMAKE_C_FLAGS_INIT "${common}")
set(CMAKE_CXX_FLAGS_INIT "${common} -stdlib=libc++")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-static -fuse-ld=lld -rtlib=compiler-rt -unwindlib=libunwind -stdlib=libc++ -lc++abi -Wl,--gc-sections")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
