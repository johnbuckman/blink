# The Linux build environment for blink render: Swift 6.4.2 (with the Static Linux SDK
# mounted at /root/.swiftpm/swift-sdks), plus cmake and ninja for OpenCASCADE.
FROM swift:6.4.2-noble
RUN apt-get update && apt-get install -y --no-install-recommends cmake ninja-build file && rm -rf /var/lib/apt/lists/*
