#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Install the public Andarium inputs in a fresh Actions checkout.
set -eu
. android/lineage-24/metadata/accepted-release.env
. kernel/mainline-6.18/artifacts/accepted-android-4k.env

release=https://github.com/imxieyi/Kernarium/releases/download/andarium-1.2
work="$PWD/.build/andarium-inputs"
mkdir -p "$work"

unpack()
{
	name=$1
	digest=$2
	destination=$3
	printf 'name\turl\tsha256\n%s.tar.gz\t%s/%s.tar.gz\t%s\n' \
		"$name" "$release" "$name" "$digest" > "$work/archive.tsv"
	dependencies/prepare.sh --archive-manifest "$work/archive.tsv" --cache "$work"
	mkdir -p "$destination"
	tar -xzf "$work/archives/$digest-$name.tar.gz" -C "$destination"
	test -d "$destination/$name"
}

unpack "$LINEAGE24_ACCEPTED_DIRECTORY_NAME" \
	16213c57d17ddaeb0831e20f444428ea8ccb7e48ed7957f21c9b4057bdccc237 "$work"
python3 android/lineage-24/tools/install-release.py --source "$work/$LINEAGE24_ACCEPTED_DIRECTORY_NAME"
if [ "${1:-}" = --kernel ]; then
	unpack "$UML_KERNEL_ARTIFACT_DIRECTORY_NAME" \
		4c193d43493822c6d263e8d5683bb1783b3ae761a9d0660d35c55117f67dd8a4 .build/kernel/artifacts
fi
printf 'ANDROID_RELEASE=%s/.build/android/releases/%s\n' "$PWD" "$LINEAGE24_ACCEPTED_DIRECTORY_NAME" >> "$GITHUB_ENV"
