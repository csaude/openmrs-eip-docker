#!/bin/sh
# Runs on a workstation with internet access, from a checkout of the
# openmrs-eip-docker version being released. Downloads the release jars (+ .SHA256)
# referenced by ./release_stuff/scripts/release_info.sh from GitHub, verifies them
# and pushes, for each supported OpenMRS version, an OCI artifact with oras to
# hub.csaude.org.mz containing:
#   - the openmrs-eip-app jar for that OpenMRS version
#   - the jars common to all versions (epts-etl-api, centralization-features-manager)
#   - release_stuff.tar.gz (the ./release_stuff folder of this checkout)
#   - install.sh (the ./install.sh of this checkout, mounted at /home/eip/install.sh)
#   - a .SHA256 file for each of the above
#
# The artifacts are tagged <release_tag>-<openmrs_version> (ex: V11.1.0-2.6.11)
# and are pulled on the HF server with pull_release_artifacts.sh
#
# Then does the same for the central server (dbsync-central) from ./central: the jars
# referenced by ./central/release_stuff/scripts/release_info.sh, ./central/release_stuff
# and ./central/install.sh, tagged <release_tag>-central (ex: 1.9.2-central)
#
# Then pushes the deployment artifacts, installed in the dbsync dir of the server by
# dbsync.sh --enable, each containing pull_release_artifacts.sh, docker-compose.yml
# (the dbsync service) and eip.template.env:
#   - <DEPLOY_ARTIFACT_REPO>:remote (also tagged latest) from ./
#   - <DEPLOY_ARTIFACT_REPO>:central from ./central, which also contains the dbsync
#     management database (docker-compose.mgt-db.yml, mgt-db.template.env, mgt-db.my.cnf)
#
# Finally builds the container image from ./Dockerfile and pushes it with the
# name referenced by ./docker-compose.yml (the remote and the central use the same image)
#
# Usage: ./publish_release_artifacts.sh
#
# Env:
#   EIP_ARTIFACT_REPO  registry repository (default: hub.csaude.org.mz/dbsync/openmrs-eip-release)
#   DEPLOY_ARTIFACT_REPO  deployment registry repository (default: hub.csaude.org.mz/dbsync/dbsync-deploy)
#   WORK_DIR           where the jars are downloaded (default: ./build/release-artifacts)
#   PUBLISH_IMAGE      set to false to skip building and pushing the image (default: true)
#
# Requires curl, tar, sha256sum, oras, docker and a previous
# "docker login hub.csaude.org.mz" (oras reuses the docker credentials).

set -e

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
EIP_ARTIFACT_REPO="${EIP_ARTIFACT_REPO:-hub.csaude.org.mz/dbsync/openmrs-eip-release}"
DEPLOY_ARTIFACT_REPO="${DEPLOY_ARTIFACT_REPO:-hub.csaude.org.mz/dbsync/dbsync-deploy}"
DEPLOY_ARTIFACT_TYPE="application/vnd.csaude.openmrs-eip.deploy"
DEPLOY_FILES="pull_release_artifacts.sh docker-compose.yml eip.template.env"
CENTRAL_DIR="$SCRIPT_DIR/central"
CENTRAL_DEPLOY_FILES="docker-compose.yml docker-compose.mgt-db.yml eip.template.env mgt-db.template.env mgt-db.my.cnf"
WORK_DIR="${WORK_DIR:-$SCRIPT_DIR/build/release-artifacts}"
GIT_REPO_URL="https://github.com/csaude/openmrs-eip-docker"
RELEASE_BASE_URL="https://github.com/csaude/openmrs-eip-docker/releases/download"
ARTIFACT_TYPE="application/vnd.csaude.openmrs-eip.release"
RELEASE_STUFF_ARCHIVE="release_stuff.tar.gz"
INSTALL_SCRIPT="install.sh"
PUBLISH_IMAGE="${PUBLISH_IMAGE:-true}"
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml"

# <openmrs_version>:<openmrs-eip-app version>, mirrors the MySQL based choice in
# release_info.sh (MySQL 8.x -> platform 2.6.x, MySQL 5.x -> platform 2.3.x)
OPENMRS_DBSYNC_VERSIONS="2.6.11:1.9.0 2.3.3:1.6.9"

REQUIRED_CMDS="curl tar sha256sum oras"

if [ "$PUBLISH_IMAGE" = "true" ]; then
	REQUIRED_CMDS="$REQUIRED_CMDS docker"

	IMAGE=$(sed -n 's/^\s*image:\s*["'\'']\{0,1\}\([^"'\'' ]*\).*/\1/p' "$COMPOSE_FILE" | head -n 1)

	if [ -z "$IMAGE" ]; then
		echo "Could not read the image name from $COMPOSE_FILE" >&2
		exit 1
	fi

	if ! grep -q "image: *$IMAGE\$" "$CENTRAL_DIR/docker-compose.yml"; then
		echo "$CENTRAL_DIR/docker-compose.yml does not use $IMAGE, the image of $COMPOSE_FILE" >&2
		exit 1
	fi
fi

for cmd in $REQUIRED_CMDS; do
	if [ -z "$(command -v $cmd)" ]; then
		echo "$cmd is required but was not found" >&2
		exit 1
	fi
done

# Commit of this checkout, recorded in the artifacts
GIT_REVISION=$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)

if [ -n "$(git -C "$SCRIPT_DIR" status --porcelain release_stuff install.sh $DEPLOY_FILES central 2>/dev/null)" ]; then
	echo "WARNING: release_stuff, install.sh, central or the deployment files have uncommitted changes, they will be published"
	GIT_REVISION="$GIT_REVISION-dirty"
fi

# release_info.sh can't be sourced here (it queries the site database), so the
# release tag and the jar names are read from it
RELEASE_INFO="$SCRIPT_DIR/release_stuff/scripts/release_info.sh"

RELEASE_VERSION_TAG=$(sed -n 's/^export RELEASE_VERSION_TAG="\(.*\)"/\1/p' "$RELEASE_INFO")
DBSYNC_VERSIONS=$(sed -n 's/^\s*DBSYNC_VERSION="\(.*\)"/\1/p' "$RELEASE_INFO")
COMMON_JARS=$(grep '^export .*_RELEASE_URL=' "$RELEASE_INFO" | grep -v 'DBSYNC_VERSION' | sed 's/.*\/\([^/]*\.jar\)".*/\1/')

if [ -z "$RELEASE_VERSION_TAG" ] || [ -z "$DBSYNC_VERSIONS" ]; then
	echo "Could not read the release information from $RELEASE_INFO" >&2
	exit 1
fi

for mapping in $OPENMRS_DBSYNC_VERSIONS; do
	dbsync_version="${mapping#*:}"
	if ! echo "$DBSYNC_VERSIONS" | grep -qx "$dbsync_version"; then
		echo "openmrs-eip-app $dbsync_version (OpenMRS ${mapping%%:*}) is not referenced by $RELEASE_INFO. Update OPENMRS_DBSYNC_VERSIONS" >&2
		exit 1
	fi
done

JARS="$COMMON_JARS"
for version in $DBSYNC_VERSIONS; do
	JARS="$JARS openmrs-eip-app-$version.jar"
done

RELEASE_NAME="EIP-Release-$RELEASE_VERSION_TAG"
RELEASE_DIR="$WORK_DIR/$RELEASE_NAME"

echo "CHECKING $RELEASE_NAME JARS:" $JARS

DOWNLOADED=0

# Downloads the jar at the url $1 (+ its .SHA256) into the current dir. The dir is
# kept between runs: the .SHA256 is always downloaded and the jar only when the
# local copy is missing or does not match it
downloadJar(){
	url="$1"
	jar=$(basename "$url")

	curl -fsSL --retry 5 --retry-delay 10 -o "$jar.SHA256" "$url.SHA256"

	if [ -f "$jar" ] && sha256sum -c --status "$jar.SHA256"; then
		echo "$jar IS UP TO DATE IN $(pwd)"
		return 0
	fi

	echo "DOWNLOADING $jar"

	# Downloaded to a temporary name so that a failed download never replaces the jar
	rm -f "$jar.part"
	curl -fSL --retry 5 --retry-delay 10 -o "$jar.part" "$url"
	mv -f "$jar.part" "$jar"
	sha256sum -c "$jar.SHA256"

	DOWNLOADED=$((DOWNLOADED + 1))
}

# Archives the release_stuff dir of $1 and copies its install.sh into the current
# dir, each with a .SHA256
packRelease(){
	echo "ARCHIVING $1/release_stuff INTO $RELEASE_STUFF_ARCHIVE"

	tar -czf "$RELEASE_STUFF_ARCHIVE" -C "$1" release_stuff
	sha256sum "$RELEASE_STUFF_ARCHIVE" > "$RELEASE_STUFF_ARCHIVE.SHA256"

	cp "$1/$INSTALL_SCRIPT" "$INSTALL_SCRIPT"
	sha256sum "$INSTALL_SCRIPT" > "$INSTALL_SCRIPT.SHA256"
}

mkdir -p "$RELEASE_DIR"
cd "$RELEASE_DIR"

for jar in $JARS; do
	downloadJar "$RELEASE_BASE_URL/$RELEASE_VERSION_TAG/$jar"
done

echo "$RELEASE_NAME JARS READY ($DOWNLOADED DOWNLOADED)"

packRelease "$SCRIPT_DIR"

for mapping in $OPENMRS_DBSYNC_VERSIONS; do
	openmrs_version="${mapping%%:*}"
	dbsync_version="${mapping#*:}"

	ARTIFACT_REF="$EIP_ARTIFACT_REPO:$RELEASE_VERSION_TAG-$openmrs_version"
	FILES="openmrs-eip-app-$dbsync_version.jar $COMMON_JARS $RELEASE_STUFF_ARCHIVE $INSTALL_SCRIPT"

	echo "PUSHING $RELEASE_NAME FOR OPENMRS $openmrs_version TO $ARTIFACT_REF"

	# Files are pushed with their bare names (relative to RELEASE_DIR) so that a pull
	# recreates the same flat layout download_release.sh produces
	oras push "$ARTIFACT_REF" \
		--artifact-type "$ARTIFACT_TYPE" \
		--annotation "org.opencontainers.image.title=$RELEASE_NAME" \
		--annotation "org.opencontainers.image.version=$RELEASE_VERSION_TAG" \
		--annotation "org.opencontainers.image.source=$GIT_REPO_URL" \
		--annotation "org.opencontainers.image.revision=$GIT_REVISION" \
		--annotation "mz.org.csaude.eip.openmrs-version=$openmrs_version" \
		--annotation "mz.org.csaude.eip.dbsync-version=$dbsync_version" \
		$(for file in $FILES; do echo "$file" "$file.SHA256"; done)

	echo "$RELEASE_NAME FOR OPENMRS $openmrs_version PUBLISHED AS $ARTIFACT_REF"
done

# The central release: release_info.sh can be read as is, its jar urls only use RELEASE_VERSION_TAG
CENTRAL_RELEASE_INFO="$CENTRAL_DIR/release_stuff/scripts/release_info.sh"
CENTRAL_RELEASE_VERSION_TAG=$(sed -n 's/^export RELEASE_VERSION_TAG="\(.*\)"/\1/p' "$CENTRAL_RELEASE_INFO")
CENTRAL_JAR_URLS=$(sed -n 's/^export .*_RELEASE_URL="\(.*\)"/\1/p' "$CENTRAL_RELEASE_INFO" \
	| sed "s/\${RELEASE_VERSION_TAG}/$CENTRAL_RELEASE_VERSION_TAG/g")

if [ -z "$CENTRAL_RELEASE_VERSION_TAG" ] || [ -z "$CENTRAL_JAR_URLS" ]; then
	echo "Could not read the release information from $CENTRAL_RELEASE_INFO" >&2
	exit 1
fi

CENTRAL_RELEASE_NAME="EIP-Release-$CENTRAL_RELEASE_VERSION_TAG"
CENTRAL_RELEASE_DIR="$WORK_DIR/central/$CENTRAL_RELEASE_NAME"
CENTRAL_JARS=""
DOWNLOADED=0

echo "CHECKING $CENTRAL_RELEASE_NAME JARS OF THE CENTRAL SERVER:" $CENTRAL_JAR_URLS

mkdir -p "$CENTRAL_RELEASE_DIR"
cd "$CENTRAL_RELEASE_DIR"

for url in $CENTRAL_JAR_URLS; do
	downloadJar "$url"
	CENTRAL_JARS="$CENTRAL_JARS $(basename "$url")"
done

echo "$CENTRAL_RELEASE_NAME JARS READY ($DOWNLOADED DOWNLOADED)"

packRelease "$CENTRAL_DIR"

ARTIFACT_REF="$EIP_ARTIFACT_REPO:$CENTRAL_RELEASE_VERSION_TAG-central"
FILES="$CENTRAL_JARS $RELEASE_STUFF_ARCHIVE $INSTALL_SCRIPT"

echo "PUSHING $CENTRAL_RELEASE_NAME FOR THE CENTRAL SERVER TO $ARTIFACT_REF"

oras push "$ARTIFACT_REF" \
	--artifact-type "$ARTIFACT_TYPE" \
	--annotation "org.opencontainers.image.title=$CENTRAL_RELEASE_NAME" \
	--annotation "org.opencontainers.image.version=$CENTRAL_RELEASE_VERSION_TAG" \
	--annotation "org.opencontainers.image.source=$GIT_REPO_URL" \
	--annotation "org.opencontainers.image.revision=$GIT_REVISION" \
	--annotation "mz.org.csaude.eip.dbsync-mode=central" \
	$(for file in $FILES; do echo "$file" "$file.SHA256"; done)

echo "$CENTRAL_RELEASE_NAME FOR THE CENTRAL SERVER PUBLISHED AS $ARTIFACT_REF"

# Pushes pull_release_artifacts.sh and the deployment files $3 of the dir $2 with the
# tags $1 (comma separated)
pushDeploymentFiles(){
	deploy_ref="$DEPLOY_ARTIFACT_REPO:$1"
	stage_dir="$WORK_DIR/deploy-${1%%,*}"

	echo "PUSHING THE DEPLOYMENT FILES ($3) OF $2 TO $deploy_ref"

	# Staged so that the files are pushed with their bare names (pull_release_artifacts.sh
	# is the same for every mode)
	rm -fr "$stage_dir"
	mkdir -p "$stage_dir"
	cp "$SCRIPT_DIR/pull_release_artifacts.sh" "$stage_dir/"
	(cd "$2" && cp $3 "$stage_dir/")

	(cd "$stage_dir" && oras push "$deploy_ref" \
		--artifact-type "$DEPLOY_ARTIFACT_TYPE" \
		--annotation "org.opencontainers.image.title=dbsync-deploy" \
		--annotation "org.opencontainers.image.version=$RELEASE_VERSION_TAG" \
		--annotation "org.opencontainers.image.source=$GIT_REPO_URL" \
		--annotation "org.opencontainers.image.revision=$GIT_REVISION" \
		--annotation "mz.org.csaude.eip.dbsync-mode=${1%%,*}" \
		pull_release_artifacts.sh $3)

	echo "DEPLOYMENT FILES PUBLISHED AS $deploy_ref"
}

# latest is the tag pulled by the first versions of dbsync.sh (remote only)
pushDeploymentFiles "remote,latest" "$SCRIPT_DIR" "docker-compose.yml eip.template.env"
pushDeploymentFiles "central" "$CENTRAL_DIR" "$CENTRAL_DEPLOY_FILES"

if [ "$PUBLISH_IMAGE" = "true" ]; then
	echo "BUILDING CONTAINER IMAGE $IMAGE"

	# --pull so that the image always starts from the latest base images
	docker build --pull -t "$IMAGE" "$SCRIPT_DIR"

	echo "PUSHING CONTAINER IMAGE $IMAGE"

	docker push "$IMAGE"

	echo "CONTAINER IMAGE PUBLISHED AS $IMAGE"
else
	echo "PUBLISH_IMAGE=$PUBLISH_IMAGE, SKIPPING THE CONTAINER IMAGE"
fi
