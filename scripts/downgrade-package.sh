#!/bin/sh
# Sent to the machine by Undo-Patch.ps1, which fills in the values. Not meant to run alone.
#
# Author: Shannon Eldridge-Kuehn
# Date:   December 2026

package='__PACKAGE__'
version='__VERSION__'

if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades "$package=$version"
elif command -v dnf >/dev/null 2>&1; then
    dnf downgrade -y "$package-$version"
elif command -v yum >/dev/null 2>&1; then
    yum downgrade -y "$package-$version"
elif command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive install --oldpackage "$package=$version"
else
    echo 'RESULT: Failed no supported package manager'
    exit 1
fi
code=$?
if [ "$code" -eq 0 ]; then echo 'RESULT: Downgraded'; else echo "RESULT: Failed exit code $code"; fi
exit "$code"
