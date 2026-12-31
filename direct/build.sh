#!/bin/sh
# Rebuilds App/Resources/scrcpy-direct.jar. Needs JAVA_HOME and ANDROID_HOME.
set -e
cd "$(dirname "$0")"
BT=$(ls -d "$ANDROID_HOME"/build-tools/* | tail -1); AJ=$(ls "$ANDROID_HOME"/platforms/*/android.jar | tail -1)
rm -rf out; mkdir out
"$JAVA_HOME/bin/javac" --release 8 -cp "$AJ" -d out src/Direct.java
"$JAVA_HOME/bin/java" -cp "$BT/lib/d8.jar" com.android.tools.r8.D8 --release --min-api 26 --lib "$AJ" --output ../App/Resources/scrcpy-direct.jar $(find out -name '*.class')
rm -rf out; sha256sum ../App/Resources/scrcpy-direct.jar
