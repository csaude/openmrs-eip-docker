#!/bin/sh
# Enables or disables dbsync on an HF (remote, dbsync-remote) or on the central
# server (central, dbsync-central). Copy it to the root of the docker project,
# next to its compose file: the OpenMRS docker project of the HF (ex:
# openmrs-docker-2.6.11) or centralization-docker-setup on the central server.
# Everything related to dbsync lives in the ./dbsync dir of that project.
#
# Usage: ./dbsync.sh --enable [--remote|--central] [openmrs_version] [release_tag]
#        ./dbsync.sh --disable
#
#   --remote, --central
#              what is deployed. When not given it is the mode of the existing
#              ./dbsync dir or, for a new one, it is asked for
#   --enable   1. installs oras when it is missing
#              2. pulls the deployment files of the mode (pull_release_artifacts.sh,
#                 docker-compose.yml, eip.template.env) from hub.csaude.org.mz
#                 into ./dbsync
#              3. sets up the configuration files: ./dbsync/eip.env and, on the
#                 central server, ./dbsync/mgt-db.env and ./dbsync/mgt-db.my.cnf
#                 - new deploy (the file is missing): <file>.mig is built from the
#                   configuration of the existing installation, which is copied (not
#                   changed): on the central server <shared dir>/conf/eip/dbsync.env,
#                   dbsync-users.properties and mgt-db.env, and
#                   ./mysql-dbsync-central/prod.my.cnf. It is asked whether to use it
#                   as <file>; if not it stops, to review it and rename it. Without an
#                   existing configuration <file> is created from the template and it
#                   stops, so that it can be filled in
#                 - upgrade (the file exists): it is never changed. When the published
#                   one changed (env files: keys added or removed) <file>.new (with the
#                   current values) and <file>.diff are created, to be applied manually
#                   (cd dbsync && patch < <file>.diff)
#              4. runs ./dbsync/pull_release_artifacts.sh, which pulls the image, the
#                 release (release_stuff, install.sh, jars) and accepts the optional
#                 openmrs_version (remote only) and release_tag arguments
#              5. remote only: when the dbsync state is missing (reinstalled HF), asks
#                 for the backup to be placed in ./dbsync/shared/bkps and restores it:
#                 - the newest mgt database dump (*.sql or *.sql.gz), only when the
#                   openmrs_eip_sender_mgt_<senderId> database does not exist
#                 - the newest debezium offsets (offsets.txt + dbhistory.txt, plain or
#                   with the same timestamp suffix), only when
#                   ./dbsync/shared/.debezium/offsets.txt does not exist
#                 and validates the state (mgt database, offsets, binlog of the offset)
#                 Existing state is never overwritten.
#              6. includes ./dbsync/docker-compose.yml in the main compose file of the
#                 project. When the project has more than one (ex: docker-compose.prod.yml
#                 and docker-compose.prod.no.db.yml on the central server) it is asked
#                 for. On the central server ./dbsync/docker-compose.mgt-db.yml (the
#                 mysql-dbsync-central database) is also included when the main compose
#                 file runs that database. The dbsync services defined by the main
#                 compose file itself (dbsync-central, mysql-dbsync-central) are removed
#                 from it, as the included files define them now (a .bak is kept)
#              Run it again to update dbsync.
#   --disable  stops and removes the dbsync containers and removes the includes from
#              the main compose file. ./dbsync (eip.env, shared data, ...) and the
#              data volumes are kept.
#
# Env:
#   MAIN_COMPOSE_FILE     main compose file of the project, instead of choosing it
#   DEPLOY_ARTIFACT_REPO  deployment registry repository (default: hub.csaude.org.mz/dbsync/dbsync-deploy)
#   ORAS_VERSION          oras version installed when it is missing (default: 1.3.5)
#
# Requires docker with the compose plugin 2.30+ (include and raw env_file support) and curl. If the
# hub repositories are private run "docker login hub.csaude.org.mz" first.

set -e

PROJECT_DIR=$(cd "$(dirname "$0")" && pwd)
DBSYNC_DIR="$PROJECT_DIR/dbsync"
DBSYNC_COMPOSE_PATH="dbsync/docker-compose.yml"
MGT_DB_COMPOSE_PATH="dbsync/docker-compose.mgt-db.yml"
MGT_DB_SERVICE="mysql-dbsync-central"
DEPLOY_STAGING_DIR="$DBSYNC_DIR/.deploy-pull"
MANAGED_MARK="# managed by dbsync.sh"
DEPLOY_ARTIFACT_REPO="${DEPLOY_ARTIFACT_REPO:-hub.csaude.org.mz/dbsync/dbsync-deploy}"
ORAS_VERSION="${ORAS_VERSION:-1.3.5}"
REGISTRY="${DEPLOY_ARTIFACT_REPO%%/*}"
BKPS_DIR="$DBSYNC_DIR/shared/bkps"
DEBEZIUM_DIR="$DBSYNC_DIR/shared/.debezium"
# Host used by the container to reach the OpenMRS database (release_stuff/scripts/db_env.sh)
DB_HOST="172.17.0.1"

usage(){
	echo "Usage: $0 --enable [--remote|--central] [openmrs_version] [release_tag]"
	echo "       $0 --disable"
}

# Mode of the existing dbsync dir, from the service of its compose file
deployedMode(){
	if grep -qs '^\s*dbsync-central:' "$DBSYNC_DIR/docker-compose.yml"; then
		echo "central"
	elif grep -qs '^\s*dbsync-remote:' "$DBSYNC_DIR/docker-compose.yml"; then
		echo "remote"
	fi
}

# Sets MODE (remote or central) and DBSYNC_CONTAINER. MODE may already be set by
# --remote or --central
chooseMode(){
	deployed_mode=$(deployedMode)

	if [ -n "$MODE" ] && [ -n "$deployed_mode" ] && [ "$MODE" != "$deployed_mode" ]; then
		echo "$DBSYNC_DIR is deployed as $deployed_mode, not as $MODE" >&2
		exit 1
	fi

	MODE="${MODE:-$deployed_mode}"

	if [ -z "$MODE" ]; then
		# The central server project has the openmrs-central service
		suggested_mode="remote"
		if grep -qs '^\s*openmrs-central:' "$PROJECT_DIR"/*compose*.yml "$PROJECT_DIR"/*compose*.yaml; then
			suggested_mode="central"
		fi

		if [ ! -t 0 ]; then
			echo "Pass --remote or --central to say what is deployed" >&2
			exit 1
		fi

		echo "What is being deployed?"
		echo "  1) remote  (dbsync-remote, on an HF)"
		echo "  2) central (dbsync-central, on the central server)"
		printf "Choose [1-2] (default: %s): " "$suggested_mode"
		read -r choice

		case "${choice:-$suggested_mode}" in
			1|remote) MODE="remote" ;;
			2|central) MODE="central" ;;
			*) echo "Invalid choice '$choice'" >&2; exit 1 ;;
		esac
	fi

	DBSYNC_CONTAINER="dbsync-$MODE"

	echo "DEPLOYMENT MODE: $MODE ($DBSYNC_CONTAINER)"
}

# Sets MAIN_COMPOSE_FILE: the one given in the env, the one that already includes
# the dbsync compose file or the only (or chosen) compose file of the project.
# With $1 = existing, only a compose file that includes it is used
chooseMainComposeFile(){
	if [ -n "$MAIN_COMPOSE_FILE" ]; then
		case "$MAIN_COMPOSE_FILE" in
			/*) ;;
			*) MAIN_COMPOSE_FILE="$PROJECT_DIR/$MAIN_COMPOSE_FILE" ;;
		esac

		if [ ! -f "$MAIN_COMPOSE_FILE" ]; then
			echo "$MAIN_COMPOSE_FILE not found" >&2
			exit 1
		fi
		return 0
	fi

	compose_files=$(ls -1 "$PROJECT_DIR"/docker-compose*.yml "$PROJECT_DIR"/docker-compose*.yaml \
		"$PROJECT_DIR"/compose*.yml "$PROJECT_DIR"/compose*.yaml 2>/dev/null || true)
	including_files=$(for file in $compose_files; do
		if grep -qs "$DBSYNC_COMPOSE_PATH.*$MANAGED_MARK" "$file"; then
			echo "$file"
		fi
	done)

	if [ -n "$including_files" ]; then
		if [ "$(echo "$including_files" | wc -l)" -gt 1 ]; then
			echo "$DBSYNC_COMPOSE_PATH is included in more than one compose file:" $including_files >&2
			echo "set MAIN_COMPOSE_FILE to the one to use" >&2
			exit 1
		fi
		MAIN_COMPOSE_FILE="$including_files"
		return 0
	fi

	[ "$1" = "existing" ] && return 0

	if [ -z "$compose_files" ]; then
		echo "No compose file found in $PROJECT_DIR, $0 must be in the root of the docker project" >&2
		exit 1
	fi

	if [ "$(echo "$compose_files" | wc -l)" -eq 1 ]; then
		MAIN_COMPOSE_FILE="$compose_files"
		return 0
	fi

	if [ ! -t 0 ]; then
		echo "$PROJECT_DIR has more than one compose file, set MAIN_COMPOSE_FILE to the one to use" >&2
		exit 1
	fi

	echo "Which compose file runs this server?"
	i=1
	for file in $compose_files; do
		echo "  $i) $(basename "$file")"
		i=$((i + 1))
	done
	printf "Choose [1-%s]: " "$((i - 1))"
	read -r choice

	i=1
	for file in $compose_files; do
		if [ "$choice" = "$i" ] || [ "$choice" = "$(basename "$file")" ]; then
			MAIN_COMPOSE_FILE="$file"
		fi
		i=$((i + 1))
	done

	if [ -z "$MAIN_COMPOSE_FILE" ]; then
		echo "Invalid choice '$choice'" >&2
		exit 1
	fi
}

runAsRoot(){
	if [ "$(id -u)" = "0" ]; then
		"$@"
	else
		sudo "$@"
	fi
}

checkDocker(){
	if [ -z "$(command -v docker)" ]; then
		echo "docker is required but was not found" >&2
		exit 1
	fi

	compose_version=$(docker compose version --short 2>/dev/null | sed 's/^v//')

	if [ -z "$compose_version" ]; then
		echo "The docker compose plugin is required but was not found" >&2
		exit 1
	fi

	compose_major=$(echo "$compose_version" | cut -d. -f1)
	compose_minor=$(echo "$compose_version" | cut -d. -f2)

	if [ "$compose_major" -lt 2 ] || { [ "$compose_major" -eq 2 ] && [ "$compose_minor" -lt 30 ]; }; then
		echo "docker compose $compose_version does not support include and raw env files, 2.30 or newer is required" >&2
		exit 1
	fi
}

# Official oras linux installation (https://oras.land/docs/installation)
installOras(){
	if [ -n "$(command -v oras)" ]; then
		echo "ORAS FOUND: $(oras version | head -n 1)"
		return 0
	fi

	case "$(uname -m)" in
		x86_64|amd64) oras_arch="amd64" ;;
		aarch64|arm64) oras_arch="arm64" ;;
		*) echo "Unsupported architecture $(uname -m) for oras" >&2; exit 1 ;;
	esac

	echo "INSTALLING ORAS $ORAS_VERSION"

	tmp_dir=$(mktemp -d)

	(
		cd "$tmp_dir"
		curl -fLO "https://github.com/oras-project/oras/releases/download/v${ORAS_VERSION}/oras_${ORAS_VERSION}_linux_${oras_arch}.tar.gz"
		mkdir -p oras-install/
		tar -zxf oras_${ORAS_VERSION}_*.tar.gz -C oras-install/
		runAsRoot mv oras-install/oras /usr/local/bin/
	) || { rm -rf "$tmp_dir"; echo "oras installation failed" >&2; exit 1; }

	rm -rf "$tmp_dir"

	echo "ORAS INSTALLED: $(oras version | head -n 1)"
}

# Pulls the deployment files into DEPLOY_STAGING_DIR and installs them in DBSYNC_DIR,
# except the configuration files (CONFIG_FILES), which are handled by setupConfigFiles
pullDeploymentFiles(){
	echo "PULLING $DEPLOY_ARTIFACT_REPO:$MODE INTO $DBSYNC_DIR"

	rm -fr "$DEPLOY_STAGING_DIR"
	mkdir -p "$DEPLOY_STAGING_DIR"

	if ! oras pull "$DEPLOY_ARTIFACT_REPO:$MODE" -o "$DEPLOY_STAGING_DIR"; then
		rm -fr "$DEPLOY_STAGING_DIR"
		echo "Could not pull $DEPLOY_ARTIFACT_REPO:$MODE. If the repository is private run \"docker login $REGISTRY\" and try again" >&2
		exit 1
	fi

	for file in "$DEPLOY_STAGING_DIR"/*; do
		if ! echo " $CONFIG_FILES " | grep -q " $(basename "$file") "; then
			cp "$file" "$DBSYNC_DIR/"
		fi
	done

	chmod +x "$DBSYNC_DIR/pull_release_artifacts.sh"
}

# Template of the configuration file $1 in the deployment files
configTemplate(){
	case "$1" in
		*.env) echo "$DEPLOY_STAGING_DIR/${1%.env}.template.env" ;;
		*) echo "$DEPLOY_STAGING_DIR/$1" ;;
	esac
}

# Prints the key=value lines of the configuration the existing (pre-dbsync.sh)
# installation used for the configuration file $1. Prints nothing when there is none
existingConfig(){
	[ "$MODE" = "central" ] || return 0

	# centralization-docker-setup keeps its configuration in the shared dir of /etc/profile.d/centralization.sh
	conf_dir="${docker_containers_shared_dir:-/home/eip/shared}/conf/eip"

	case "$1" in
		eip.env)
			if [ -f "$conf_dir/dbsync.env" ]; then
				EXISTING_CONFIG_SOURCES="$conf_dir/dbsync.env"
				cat "$conf_dir/dbsync.env"
				echo ""
			fi
			# Without the databases in the compose file (docker-compose.prod.no.db.yml) the
			# old service reached them through extra_hosts with these shell variables
			if [ -n "$EXISTING_CONFIG_SOURCES" ] && ! echo " $DBSYNC_COMPOSE_PATHS " | grep -q " $MGT_DB_COMPOSE_PATH "; then
				for host_var in openmrs_db_host dbsync_db_host; do
					host_value=$(eval echo "\${$host_var:-}")
					if [ -n "$host_value" ]; then
						echo "MIGRATED $host_var=$host_value FROM THE SHELL (it was an extra_hosts entry)" >&2
						echo "$host_var=$host_value"
					fi
				done
			fi
			# <user>=<password> of the dbsync console
			if [ -f "$conf_dir/dbsync-users.properties" ]; then
				EXISTING_CONFIG_SOURCES="$EXISTING_CONFIG_SOURCES $conf_dir/dbsync-users.properties"
				grep -v '^[[:space:]]*\(#\|$\)' "$conf_dir/dbsync-users.properties" | head -n 1 | tr -d '\r' \
					| sed 's/^\([^=]*\)=\(.*\)$/eip_user=\1\neip_pass=\2/'
			fi ;;
		mgt-db.env)
			if [ -f "$conf_dir/mgt-db.env" ]; then
				EXISTING_CONFIG_SOURCES="$conf_dir/mgt-db.env"
				cat "$conf_dir/mgt-db.env"
			fi ;;
		mgt-db.my.cnf)
			if [ -f "$PROJECT_DIR/mysql-dbsync-central/prod.my.cnf" ]; then
				EXISTING_CONFIG_SOURCES="$PROJECT_DIR/mysql-dbsync-central/prod.my.cnf"
				cat "$EXISTING_CONFIG_SOURCES"
			fi ;;
	esac
}

# Prints the env template $1 with the values of the key=value lines of the file $2
# (the last one wins). The keys of $2 that are not in the template are kept at the end
mergeEnv(){
	awk '
		function key(line) { return substr(line, 1, index(line, "=") - 1) }
		/^[ \t]*(#|$)/ { if (FNR == NR) next; print; next }
		{ sub(/\r$/, "") }
		FNR == NR { if (index($0, "=") > 1) { k = key($0); if (!(k in value)) order[++n] = k; value[k] = substr($0, index($0, "=") + 1) } next }
		index($0, "=") > 1 && (key($0) in value) { k = key($0); print k "=" value[k]; used[k] = 1; next }
		{ print }
		END {
			for (i = 1; i <= n; i++) if (!(order[i] in used)) extra = extra order[i] "=" value[order[i]] "\n"
			if (extra != "") printf "\n# Not in the template, kept from the existing configuration\n%s", extra
		}' "$2" "$1"
}

# Keys of the env file $1, sorted
envKeys(){
	sed -n 's/^\([A-Za-z_][A-Za-z0-9_.]*\)=.*/\1/p' "$1" | sort -u
}

# Creates the configuration files of DBSYNC_DIR (CONFIG_FILES) that are missing and
# reports the changes of the published ones:
#   - new deploy: <file>.mig, built from the configuration of the existing installation
#     (copied, it is not changed), to be reviewed and used as <file>. When there is
#     none, <file> is created from the template, to be filled in
#   - upgrade: <file> is kept. When the published one changed (env: keys added or
#     removed), <file>.new (the new one, with the values of <file> for env files) and
#     <file>.diff (diff -u <file> <file>.new) are created, to be applied manually
# Sets CONFIG_PENDING when a file still has to be reviewed or filled in
setupConfigFiles(){
	CONFIG_PENDING=""
	CONFIG_UPDATES=""
	# The files hold passwords
	previous_umask=$(umask)
	umask 077

	for config in $CONFIG_FILES; do
		target="$DBSYNC_DIR/$config"
		template=$(configTemplate "$config")

		if [ -f "$target" ]; then
			rm -f "$target.new" "$target.diff"

			case "$config" in
				*.env)
					mergeEnv "$template" "$target" > "$target.new"
					[ "$(envKeys "$target")" = "$(envKeys "$target.new")" ] && rm -f "$target.new" ;;
				*)
					cmp -s "$template" "$target" || cp "$template" "$target.new" ;;
			esac

			if [ -f "$target.new" ]; then
				chmod --reference="$target" "$target.new"
				# Run in DBSYNC_DIR so that it can be applied there with: patch < <file>.diff
				(cd "$DBSYNC_DIR" && diff -u "$config" "$config.new" > "$config.diff") || true
				CONFIG_UPDATES="$CONFIG_UPDATES $target.diff"
			fi
			continue
		fi

		if [ -f "$target.mig" ]; then
			echo "$target.mig EXISTS (FROM A PREVIOUS RUN), IT IS KEPT"
		else
			EXISTING_CONFIG_SOURCES=""
			# Not in a subshell, so that EXISTING_CONFIG_SOURCES is set
			existingConfig "$config" > "$target.mig.values"

			if [ -n "$EXISTING_CONFIG_SOURCES" ]; then
				case "$config" in
					*.env) mergeEnv "$template" "$target.mig.values" > "$target.mig" ;;
					*) cp "$target.mig.values" "$target.mig" ;;
				esac
				rm -f "$target.mig.values"
				chmod 600 "$target.mig"
				echo "MIGRATED THE EXISTING CONFIGURATION ($EXISTING_CONFIG_SOURCES) INTO $target.mig"

				case "$config" in
					*.env)
						# Keys of the template the existing configuration does not have
						placeholders=$(awk -F= 'NR == FNR { if (/^[A-Za-z_][A-Za-z0-9_.]*=/) template[$0] = 1; next }
							/^[A-Za-z_][A-Za-z0-9_.]*=[A-Z][A-Z0-9_]*$/ && ($0 in template) { print $1 }' "$template" "$target.mig")
						if [ -n "$placeholders" ]; then
							echo "WARNING: not in the existing configuration, still the template placeholders in $target.mig:" $placeholders
						fi ;;
				esac

				if grep -q '^[^#]*=.*\$' "$target.mig"; then
					echo "WARNING: $target.mig has values with \$. They are used as written now, so a \$\$"
					echo "that the old compose file turned into \$ must be changed to a single \$"
				fi
			else
				rm -f "$target.mig.values"
				cp "$template" "$target"
				chmod 600 "$target"
				echo "$target WAS CREATED FROM THE TEMPLATE, FILL IT IN"
				CONFIG_PENDING="$CONFIG_PENDING $target"
				continue
			fi
		fi

		answer=""
		if [ -t 0 ]; then
			printf "Use %s as %s? [y/N]: " "$target.mig" "$target"
			read -r answer
		fi

		case "$answer" in
			y|Y|yes)
				cp "$target.mig" "$target"
				chmod 600 "$target"
				echo "$target CREATED FROM $target.mig" ;;
			*)
				CONFIG_PENDING="$CONFIG_PENDING $target.mig" ;;
		esac
	done

	umask "$previous_umask"
	rm -fr "$DEPLOY_STAGING_DIR"
}

# Is the compose file $1 (relative to the project dir) included by dbsync.sh in the main compose file
isIncluded(){
	grep -q "$1.*$MANAGED_MARK" "$MAIN_COMPOSE_FILE"
}

# awk program over a compose file that drops the service $svc (its key under
# "services:" and the lines indented below it). Exits 1 when it is not defined
REMOVE_SERVICE_AWK='
	function indent(line) { match(line, /^ */); return RLENGTH }
	/^services:[ \t]*(#.*)?$/ { in_services = 1; print; next }
	/^[^ \t#]/ { in_services = 0 }
	skipping {
		# Blank and comment lines are kept only when the service ends after them
		if ($0 ~ /^[ \t]*(#.*)?$/) { held = held $0 "\n"; next }
		if (indent($0) > key_indent) { held = ""; next }
		skipping = 0; printf "%s", held; held = ""
	}
	in_services && child_indent == "" && $0 ~ /^ +[^ #]/ { child_indent = indent($0) }
	in_services && indent($0) == child_indent && $0 ~ ("^ +" svc ":[ \t]*(#.*)?$") {
		skipping = 1; key_indent = indent($0); removed = 1; next
	}
	{ print }
	END { printf "%s", held; exit !removed }'

definesService(){
	awk -v svc="$1" "$REMOVE_SERVICE_AWK" "$MAIN_COMPOSE_FILE" > /dev/null
}

# Compose files of the dbsync dir to include and the services they define. The
# management database of the central server is only included when the main compose
# file runs it (or it was already included)
setDbsyncComposeFiles(){
	DBSYNC_COMPOSE_PATHS="$DBSYNC_COMPOSE_PATH"
	DBSYNC_SERVICES="$DBSYNC_CONTAINER"

	if [ "$MODE" = "central" ] && { isIncluded "$MGT_DB_COMPOSE_PATH" || definesService "$MGT_DB_SERVICE"; }; then
		DBSYNC_COMPOSE_PATHS="$DBSYNC_COMPOSE_PATHS $MGT_DB_COMPOSE_PATH"
		DBSYNC_SERVICES="$DBSYNC_SERVICES $MGT_DB_SERVICE"
	fi
}

# Includes the dbsync compose files in the main compose file. The dbsync services
# defined by the main compose file (ex: dbsync-central and mysql-dbsync-central in
# the one of centralization-docker-setup) are removed from it, as they are now
# defined by the included files (a service defined twice would be merged by compose)
includeDbsync(){
	changes=""
	work_file="$MAIN_COMPOSE_FILE.dbsync-tmp"

	cp "$MAIN_COMPOSE_FILE" "$work_file"

	for service in $DBSYNC_SERVICES; do
		if awk -v svc="$service" "$REMOVE_SERVICE_AWK" "$work_file" > "$work_file.new"; then
			mv -f "$work_file.new" "$work_file"
			echo "REMOVING THE $service SERVICE FROM $MAIN_COMPOSE_FILE (it is defined in $DBSYNC_DIR)"
			changes="yes"
		else
			rm -f "$work_file.new"
		fi
	done

	for path in $DBSYNC_COMPOSE_PATHS; do
		if grep -q "$path.*$MANAGED_MARK" "$work_file"; then
			echo "$path IS ALREADY INCLUDED IN $MAIN_COMPOSE_FILE"
			continue
		fi

		echo "INCLUDING $path IN $MAIN_COMPOSE_FILE"

		if grep -q '^include:' "$work_file"; then
			sed -i "/^include:/a\\  - $path $MANAGED_MARK" "$work_file"
		else
			printf '\ninclude: %s\n  - %s %s\n' "$MANAGED_MARK" "$path" "$MANAGED_MARK" >> "$work_file"
		fi
		changes="yes"
	done

	if [ -z "$changes" ]; then
		rm -f "$work_file"
		return 0
	fi

	if ! (cd "$PROJECT_DIR" && docker compose -f "$work_file" config --quiet); then
		echo "The resulting $MAIN_COMPOSE_FILE would not be valid, it was not changed. If it uses" >&2
		echo "variables of the shell (ex: /etc/profile.d/centralization.sh on the central server)," >&2
		echo "load them first" >&2
		rm -f "$work_file"
		exit 1
	fi

	cp "$MAIN_COMPOSE_FILE" "$MAIN_COMPOSE_FILE.bak"
	# cat keeps the owner and the mode of the file
	cat "$work_file" > "$MAIN_COMPOSE_FILE"
	rm -f "$work_file"

	echo "BACKUP OF THE PREVIOUS FILE IN $MAIN_COMPOSE_FILE.bak"
}

excludeDbsync(){
	if ! isIncluded "dbsync/"; then
		echo "THE DBSYNC COMPOSE FILES ARE NOT INCLUDED IN $MAIN_COMPOSE_FILE"
		return 0
	fi

	echo "REMOVING THE DBSYNC COMPOSE FILES FROM $MAIN_COMPOSE_FILE"

	cp "$MAIN_COMPOSE_FILE" "$MAIN_COMPOSE_FILE.bak"

	# Removes the include items and, when nothing else is included, the "include:"
	# line (and the blank line before it) added by includeDbsync
	awk -v path="dbsync/" -v mark="$MANAGED_MARK" '
		index($0, path) && index($0, mark) { next }
		{ lines[++n] = $0 }
		END {
			for (i = 1; i <= n; i++) {
				if (lines[i] ~ /^include:/ && index(lines[i], mark) && !(i < n && lines[i + 1] ~ /^[ \t]+-/)) {
					if (count > 0 && out[count] == "") count--
					continue
				}
				out[++count] = lines[i]
			}
			for (i = 1; i <= count; i++) print out[i]
		}' "$MAIN_COMPOSE_FILE.bak" > "$MAIN_COMPOSE_FILE"

	echo "BACKUP OF THE PREVIOUS FILE IN $MAIN_COMPOSE_FILE.bak"
}

# Value of the variable $1 in eip.env (read as written, like docker-compose.yml does)
envValue(){
	sed -n "s/^$1=//p" "$DBSYNC_DIR/eip.env" | tail -n 1 | tr -d '\r'
}

# Runs the mysql client of the dbsync image against the OpenMRS MySQL server,
# passing stdin through
mysqlClient(){
	docker run --rm -i --network host -e MYSQL_PWD="$DB_PASSWD" --entrypoint mysql "$DBSYNC_IMAGE" \
		-h "$DB_HOST" -P "$DB_PORT" -u root "$@"
}

mysqlQuery(){
	mysqlClient -N -e "$1" < /dev/null 2>/dev/null
}

mgtDbExists(){
	[ "$(mysqlQuery "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name = '$MGT_DB'")" = "1" ]
}

# Prints the binlog file the debezium offsets file $1 points to
offsetBinlog(){
	grep -ao '"file":"[^"]*"' "$1" | tail -n 1 | cut -d'"' -f4
}

# Imports the newest mgt database dump of BKPS_DIR into MGT_DB
restoreMgtDb(){
	dump=$(ls -1t "$BKPS_DIR"/*.sql "$BKPS_DIR"/*.sql.gz 2>/dev/null | head -n 1)

	if [ -z "$dump" ]; then
		echo "NO MGT DATABASE DUMP (*.sql, *.sql.gz) FOUND IN $BKPS_DIR"
		return 0
	fi

	case "$dump" in
		*.gz) read_dump="gzip -dc" ;;
		*) read_dump="cat" ;;
	esac

	# A dump made with --databases selects its own database, which must be this site's
	dump_db=$($read_dump "$dump" | grep -m 1 -i '^USE `' | cut -d'`' -f2)

	if [ -n "$dump_db" ] && [ "$dump_db" != "$MGT_DB" ]; then
		echo "WARNING: $dump is a dump of $dump_db, not of $MGT_DB. It was not restored" >&2
		return 0
	fi

	echo "RESTORING $MGT_DB FROM $dump"

	mysqlQuery "CREATE DATABASE IF NOT EXISTS \`$MGT_DB\`" || true

	if ! $read_dump "$dump" | mysqlClient "$MGT_DB"; then
		echo "WARNING: the restore of $dump failed" >&2
		return 0
	fi

	echo "$MGT_DB RESTORED FROM $dump"
}

# Copies the newest debezium offsets of BKPS_DIR to DEBEZIUM_DIR
restoreOffsets(){
	if [ -f "$BKPS_DIR/offsets.txt" ] && [ -f "$BKPS_DIR/dbhistory.txt" ]; then
		offsets_bkp="$BKPS_DIR/offsets.txt"
		history_bkp="$BKPS_DIR/dbhistory.txt"
	else
		# offsets.txt<timestamp> and dbhistory.txt<timestamp> (dbsync_state_bkp.sh)
		offsets_bkp=$(ls -1 "$BKPS_DIR"/offsets.txt?* 2>/dev/null | sort | tail -n 1)
		history_bkp="$BKPS_DIR/dbhistory.txt${offsets_bkp#"$BKPS_DIR"/offsets.txt}"
	fi

	if [ -z "$offsets_bkp" ]; then
		echo "NO DEBEZIUM OFFSETS (offsets.txt, dbhistory.txt) FOUND IN $BKPS_DIR"
		return 0
	fi

	if [ ! -f "$history_bkp" ]; then
		echo "WARNING: $offsets_bkp has no matching $(basename "$history_bkp"). The offsets were not restored" >&2
		return 0
	fi

	echo "RESTORING THE DEBEZIUM OFFSETS FROM $offsets_bkp AND $history_bkp"

	mkdir -p "$DEBEZIUM_DIR"
	cp "$offsets_bkp" "$DEBEZIUM_DIR/offsets.txt"
	cp "$history_bkp" "$DEBEZIUM_DIR/dbhistory.txt"
}

# Checks that the mgt database and the offsets exist and are usable together.
# Returns 1 when dbsync would not continue from where it stopped
validateDbsyncState(){
	state_ok=0

	echo ""
	echo "VALIDATING THE DBSYNC STATE"

	if mgtDbExists; then
		tables=$(mysqlQuery "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$MGT_DB'")
		echo "  OK      mgt database $MGT_DB exists ($tables tables)"
	else
		echo "  MISSING mgt database $MGT_DB"
		state_ok=1
	fi

	if [ -f "$DEBEZIUM_DIR/offsets.txt" ] && [ -f "$DEBEZIUM_DIR/dbhistory.txt" ]; then
		binlog=$(offsetBinlog "$DEBEZIUM_DIR/offsets.txt")

		if [ -z "$binlog" ]; then
			echo "  INVALID debezium offsets: no binlog position found in $DEBEZIUM_DIR/offsets.txt"
			state_ok=1
		elif mysqlQuery "SHOW BINARY LOGS" | awk '{ print $1 }' | grep -qx "$binlog"; then
			echo "  OK      debezium offsets point to $binlog, which exists in MySQL"
		else
			echo "  INVALID debezium offsets point to $binlog, which no longer exists in MySQL (purged)"
			state_ok=1
		fi
	else
		echo "  MISSING debezium offsets in $DEBEZIUM_DIR"
		state_ok=1
	fi

	if [ $state_ok -ne 0 ]; then
		echo ""
		echo "WARNING: dbsync will not continue from where it stopped. If this is not a new site,"
		echo "the changes made since the last sync will not be sent. After starting dbsync run"
		echo "the re-sync with the last sync date given by the central team:"
		echo "  docker exec -i $DBSYNC_CONTAINER /home/eip/scripts/db_re_sync.sh 'YYYY-MM-DD'"
	fi

	return $state_ok
}

# On a reinstalled HF (no mgt database and/or no debezium offsets) restores the
# backup placed in BKPS_DIR, then validates the state. Existing state is kept.
restoreDbsyncState(){
	DB_PORT=$(envValue openmrs_db_port)
	DB_PASSWD=$(envValue spring_openmrs_datasource_password)
	MGT_DB="openmrs_eip_sender_mgt_$(envValue db_sync_senderId)"
	DBSYNC_IMAGE=$(sed -n 's/^\s*image:\s*["'\'']\{0,1\}\([^"'\'' ]*\).*/\1/p' "$DBSYNC_DIR/docker-compose.yml" | head -n 1)

	if [ "$(docker container inspect -f '{{.State.Running}}' "$DBSYNC_CONTAINER" 2>/dev/null)" = "true" ]; then
		echo "$DBSYNC_CONTAINER IS RUNNING, THE DBSYNC STATE IS NOT CHECKED NOR RESTORED"
		return 0
	fi

	if [ "$(mysqlQuery "SELECT 1")" != "1" ]; then
		echo "WARNING: could not connect to MySQL at $DB_HOST:$DB_PORT with the eip.env settings," >&2
		echo "the dbsync state was not checked nor restored" >&2
		return 0
	fi

	restore_mgt_db=false
	restore_offsets=false
	mgtDbExists || restore_mgt_db=true
	[ -f "$DEBEZIUM_DIR/offsets.txt" ] || restore_offsets=true

	if [ "$restore_mgt_db" = "false" ] && [ "$restore_offsets" = "false" ]; then
		echo "DBSYNC STATE FOUND (mgt database and debezium offsets), NOTHING TO RESTORE"
		validateDbsyncState || true
		return 0
	fi

	mkdir -p "$BKPS_DIR"

	echo ""
	echo "THE DBSYNC STATE IS MISSING:"
	[ "$restore_mgt_db" = "true" ] && echo "  - mgt database $MGT_DB"
	[ "$restore_offsets" = "true" ] && echo "  - debezium offsets ($DEBEZIUM_DIR/offsets.txt)"

	if [ -t 0 ]; then
		echo ""
		echo "If this HF was reinstalled, place the latest dbsync backup in $BKPS_DIR:"
		echo "  - the mgt database dump (*.sql or *.sql.gz)"
		echo "  - offsets.txt and dbhistory.txt (or offsets.txt<timestamp> and dbhistory.txt<timestamp>)"
		printf "Press Enter to restore what is there, or type 'skip' for a new site: "
		read -r answer

		if [ "$answer" = "skip" ]; then
			echo "RESTORE SKIPPED"
			validateDbsyncState || true
			return 0
		fi
	fi

	[ "$restore_mgt_db" = "true" ] && restoreMgtDb
	[ "$restore_offsets" = "true" ] && restoreOffsets

	validateDbsyncState || true
}

enableDbsync(){
	chooseMode
	chooseMainComposeFile
	checkDocker
	installOras
	setDbsyncComposeFiles

	CONFIG_FILES="eip.env"
	echo " $DBSYNC_COMPOSE_PATHS " | grep -q " $MGT_DB_COMPOSE_PATH " && CONFIG_FILES="$CONFIG_FILES mgt-db.env mgt-db.my.cnf"

	mkdir -p "$DBSYNC_DIR"
	pullDeploymentFiles
	setupConfigFiles

	if [ -n "$CONFIG_PENDING" ]; then
		echo ""
		echo "TO BE REVIEWED OR FILLED IN BEFORE DBSYNC CAN BE ENABLED:"
		for file in $CONFIG_PENDING; do
			case "$file" in
				*.mig) echo "  $file: review it and rename it to $(basename "${file%.mig}") (mv $file ${file%.mig})" ;;
				*) echo "  $file: fill it in with the values of this server" ;;
			esac
		done
		echo "The values are used as written (\$ included). Then run $0 --enable again."
		exit 2
	fi

	if [ "$MODE" = "central" ]; then
		"$DBSYNC_DIR/pull_release_artifacts.sh" central "$@"
	else
		"$DBSYNC_DIR/pull_release_artifacts.sh" "$@"

		restoreDbsyncState
	fi

	includeDbsync

	if [ -n "$CONFIG_UPDATES" ]; then
		echo ""
		echo "THE PUBLISHED CONFIGURATION CHANGED, THE CURRENT FILES WERE KEPT. Apply the changes manually:"
		for file in $CONFIG_UPDATES; do
			echo "  $file (the new file is ${file%.diff}.new)"
		done
	fi

	echo ""
	echo "DBSYNC ENABLED. Start or update it with:"
	echo "  cd $PROJECT_DIR && docker compose -f $(basename "$MAIN_COMPOSE_FILE") up -d $DBSYNC_SERVICES"
}

disableDbsync(){
	chooseMode
	chooseMainComposeFile existing
	checkDocker

	containers="$DBSYNC_CONTAINER"
	[ "$MODE" = "central" ] && [ -n "$MAIN_COMPOSE_FILE" ] && isIncluded "$MGT_DB_COMPOSE_PATH" && containers="$containers $MGT_DB_SERVICE"

	for container in $containers; do
		if docker container inspect "$container" > /dev/null 2>&1; then
			echo "STOPPING AND REMOVING THE $container CONTAINER"
			docker stop "$container"
			docker rm "$container"
		fi
	done

	if [ -n "$MAIN_COMPOSE_FILE" ]; then
		excludeDbsync
	else
		echo "THE DBSYNC COMPOSE FILES ARE NOT INCLUDED IN ANY COMPOSE FILE OF $PROJECT_DIR"
	fi

	echo ""
	echo "DBSYNC DISABLED. $DBSYNC_DIR was kept (and the data volumes)."
}

action="$1"
[ $# -gt 0 ] && shift

MODE=""
args=""
for arg in "$@"; do
	case "$arg" in
		--remote) MODE="remote" ;;
		--central) MODE="central" ;;
		*) args="$args $arg" ;;
	esac
done

# The release arguments (openmrs_version, release_tag) have no spaces
# shellcheck disable=SC2086
set -- $args

case "$action" in
	--enable) enableDbsync "$@" ;;
	--disable) disableDbsync ;;
	*) usage; exit 1 ;;
esac
