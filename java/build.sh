#!/bin/bash
# Builds java/ibcp-login.jar from src/ibcpa/IbcpLogin.java.
#
# Needs a JDK (javac and jar); the finished jar runs on the JRE 8 the gateway
# already requires, so the container does not need one. Bytecode is pinned to 1.8
# for that reason.
set -e

HERE="$(cd "$(dirname "$BASH_SOURCE")" && pwd)"
CLASSES="$HERE/build/classes"
JAR="$HERE/ibcp-login.jar"

rm -rf "$CLASSES"
mkdir -p "$CLASSES"

if javac -version >/dev/null 2>&1; then
    javac -source 1.8 -target 1.8 -d "$CLASSES" "$HERE"/src/ibcpa/*.java 2>/dev/null \
        || javac --release 8 -d "$CLASSES" "$HERE"/src/ibcpa/*.java
else
    # No JDK, but the gateway JRE is enough for the Eclipse compiler, which is a
    # single jar. Fetch it once: https://repo1.maven.org/maven2/org/eclipse/jdt/
    ECJ="${ECJ_JAR:-/tmp/ecj.jar}"
    RT="$(/usr/libexec/java_home)/lib/rt.jar"
    java -jar "$ECJ" -source 1.8 -target 1.8 -bootclasspath "$RT" \
        -classpath "$(dirname "$RT")/jce.jar:$(dirname "$RT")/jsse.jar" \
        -d "$CLASSES" "$HERE"/src/ibcpa/*.java
fi

jar --create --file "$JAR" --main-class ibcpa.IbcpLogin -C "$CLASSES" .
echo "wrote $JAR"
