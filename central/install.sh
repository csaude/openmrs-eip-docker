#!/bin/sh
# Command of the dbsync-central container (replaces run.prod.sh and init.prod.sh of
# centralization-docker-setup). Installs the release mounted from the dbsync dir of
# the central server project and starts the receiver.
#
# The release (release_stuff and the jars) is pulled on the host by
# pull_release_artifacts.sh, the installation only verifies it. A new container
# (ex: docker compose up -d after a pull) installs the release again.
#
#ENV
HOME_DIR="/home/eip"
SHARED_DIR="$HOME_DIR/shared"
SETUP_STOCK_DIR="/home/openmrs-eip-docker"
SETUP_STOCK_STUFF_DIR="$SETUP_STOCK_DIR/release_stuff"
SETUP_STOCK_SCRIPTS_DIR="$SETUP_STOCK_STUFF_DIR/scripts"
SCRIPTS_DIR="$HOME_DIR/scripts"
INSTALL_FINISHED_REPORT_FILE="$HOME_DIR/install_finished_report_file"
USERS_FILE="$HOME_DIR/dbsync-users.properties"
LOG_FILE="$SHARED_DIR/logs/install/install.log"

mkdir -p "$(dirname "$LOG_FILE")"

log(){
	echo "$1 at $(date +%Y-%m-%d_%H-%M-%S)" | tee -a "$LOG_FILE"
}

. $SETUP_STOCK_SCRIPTS_DIR/commons.sh
. $SETUP_STOCK_SCRIPTS_DIR/release_info.sh

RELEASES_DIR="$SHARED_DIR/releases/$RELEASE_NAME"

# The receiver needs the OpenMRS and the dbsync management databases, which may
# still be starting (ex: after a restart of the server). MYSQL_WAIT_SECONDS can be set in eip.env
for db in "$openmrs_db_host:$openmrs_db_port" "$dbsync_db_host:$dbsync_db_port"; do
	if ! waitForMysql "${db%:*}" "${db##*:}" "$spring_openmrs_datasource_user" "$spring_openmrs_datasource_password" "${MYSQL_WAIT_SECONDS:-300}"; then
		log "MYSQL $db IS NOT AVAILABLE, CHECK THE DATABASE HOSTS, PORTS AND spring_openmrs_datasource_user/password IN eip.env. Exiting"
		exit 1
	fi
done

if [ -f "$INSTALL_FINISHED_REPORT_FILE" ]; then
	log "INSTALLATION ALREADY FINISHED"
else
	log "INSTALLING $RELEASE_NAME ($RELEASE_DESC)"

	cp -R $SETUP_STOCK_STUFF_DIR/* $HOME_DIR/
	chmod +x $SCRIPTS_DIR/*.sh

	for url in "$OPENMRS_EIP_APP_RELEASE_URL" "$CENTRALIZATION_FEATURES_MANAGER_RELEASE_URL"; do
		jar=$(basename "$url")

		if [ ! -f "$RELEASES_DIR/$jar" ] || ! (cd "$RELEASES_DIR" && sha256sum -c --status "$jar.SHA256"); then
			log "$jar IS MISSING OR DOES NOT MATCH ITS SHA256 IN $RELEASES_DIR. Run pull_release_artifacts.sh in the dbsync dir of the host and recreate the container. Exiting"
			exit 1
		fi
	done

	cp "$RELEASES_DIR/$(basename "$OPENMRS_EIP_APP_RELEASE_URL")" $HOME_DIR/openmrs-eip-app.jar
	cp "$RELEASES_DIR/$(basename "$CENTRALIZATION_FEATURES_MANAGER_RELEASE_URL")" $HOME_DIR/centralization-features-manager.jar

	log "JARS OF $RELEASE_NAME INSTALLED"

	# Users of the dbsync console (<user>=<password>)
	if [ -n "$eip_user" ]; then
		printf '%s=%s\n' "$eip_user" "$eip_pass" > "$USERS_FILE"
	else
		log "WARNING: eip_user is not set in eip.env, the dbsync console users were not configured"
	fi

	$SCRIPTS_DIR/install_crons.sh

	echo "Installation of $RELEASE_NAME finished at $(date +%Y-%m-%d_%H-%M-%S)" >> $INSTALL_FINISHED_REPORT_FILE
	log "INSTALLATION FINISHED"
fi

cron

cd $HOME_DIR

exec $SCRIPTS_DIR/eip_startup.sh
