# The login helper is compiled against Java 8 bytecode, which is what the
# gateway needs too, so a JDK is only ever a build dependency.
FROM debian:bookworm-slim AS login_build
USER root
RUN apt-get update && \
    apt-get install -y --no-install-recommends default-jdk-headless && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*
ADD java /tmp/java
WORKDIR /tmp/java
RUN bash build.sh

FROM debian:bookworm-slim
USER root
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get install -y --no-install-recommends curl unzip sudo procps socat tzdata ncurses-base ncurses-bin init-system-helpers ca-certificates && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*
RUN useradd -ms /bin/bash -u 2000 ibcp && \
    adduser ibcp sudo && \
    echo '%sudo ALL=(ALL) NOPASSWD:ALL' >> /etc/sudoers

# The gateway ships no JRE: bin/run.sh runs whatever `java` is on PATH, and its
# own classes are Java 8 (major 52), so Debian's JRE 17 is not a safe match.
# Temurin 8 is pinned by checksum and unpacked once for either build arch.
ARG TEMURIN_RELEASE=jdk8u504-b01
ARG JRE_SHA256_X64=52dcd578baca1d3e449ea86768a9129c0ee04d7b22565695498353cc66940c61
ARG JRE_SHA256_ARM64=9ae9c4dd80fc8f3c4081b480c7d42346e9e4cbee5ae58198fca11e0fc1a19163
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64) _name=OpenJDK8U-jre_x64_linux_hotspot_8u504b01.tar.gz; _sha=$JRE_SHA256_X64 ;; \
        arm64) _name=OpenJDK8U-jre_aarch64_linux_hotspot_8u504b01.tar.gz; _sha=$JRE_SHA256_ARM64 ;; \
        *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -kfL "https://github.com/adoptium/temurin8-binaries/releases/download/$TEMURIN_RELEASE/$_name" -o /tmp/jre.tar.gz; \
    printf '%s  %s\n' "$_sha" /tmp/jre.tar.gz | sha256sum -c -; \
    mkdir -p /opt/java; \
    tar -xzf /tmp/jre.tar.gz -C /opt/java --strip-components=1; \
    rm -f /tmp/jre.tar.gz; \
    /opt/java/bin/java -version
ENV JAVA_HOME=/opt/java
ENV PATH="/opt/java/bin:${PATH}"

# Repo layout kept as-is so IBCP_LOGIN_JAR's default (../java/ibcp-login.jar
# next to the scripts) resolves without an extra variable.
ADD scripts /opt/ibcpa/scripts/
COPY --from=login_build /tmp/java/ibcp-login.jar /opt/ibcpa/java/ibcp-login.jar
RUN chmod a+rx /opt/ibcpa/scripts/* /opt/ibcpa/java /opt/ibcpa/java/*
USER ibcp
WORKDIR /home/ibcp

# IBCP_PORT on 0.0.0.0 for the published port, proxied by socat to the gateway
# so it still sees a localhost client.
EXPOSE 5000/tcp
EXPOSE 5001/tcp
# The start period covers a slow download plus a first login, so a container that
# is still installing reports starting rather than unhealthy.
HEALTHCHECK --interval=60s --timeout=5s --start-period=300s --retries=3 \
    CMD /opt/ibcpa/scripts/health.sh
ENTRYPOINT ["/opt/ibcpa/scripts/manager.sh"]
