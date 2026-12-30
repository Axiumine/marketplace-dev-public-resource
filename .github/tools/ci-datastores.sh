#!/usr/bin/env bash
# Throwaway datastores for the suites that need real ones, in CI only (gates.yml). Identical in every marketplace package.
#
#   ci-datastores.sh up    start what this package's suites need and write their settings to $GITHUB_ENV
#   ci-datastores.sh down  remove the containers, and the .env written by `up`
#
# What is needed is read from the package, never from its name:
#   test/integration/*.itest.mts   a three-master Redis cluster with an ACL user held to the suite's namespace
#   the same, and MONGO_TEST_DB    a MongoDB replica set with the two MONGO_TEST_* users, and the marketplace-db-setup
#   in the `env` template          checkout whose migrations the suite replays
#   test/migrations.test.mjs       the MongoDB replica set alone
#   initClamScan( in src/          a ClamAV daemon on a unix socket under $RUNNER_TEMP, named by CLAMD_SOCKET: no runner
#                                  needs a daemon of its own
#
# Every password is made here and dies with the containers. Ports are on 127.0.0.1, drawn from 12000-12999 (the range a
# hardened runner opens) and drawn again when one is taken, because several jobs can share a host.
set -euo pipefail

MONGO_IMAGE='mongo:8.0@sha256:4a4ab5d4834207389e0d7270fac988e21ffedccecba77991a552f755df229907'
REDIS_IMAGE='redis:7.4-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe'
# 1.4: ClamAV 1.5 does not start under a rootless daemon on a host that carries the distribution's AppArmor profiles for it.
CLAMAV_IMAGE='clamav/clamav:1.4@sha256:e52e6f2993b54546561fc1f574e5ceba98c05f1b09fc74471f54297cabb3f89b'

prefix="ci-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}-$(printf '%s' "${RUNNER_NAME:?}" | tr -c 'A-Za-z0-9_.-' '-')"

if [ "${1:-}" = down ]; then
	docker rm -f "$prefix-mongo" "$prefix-redis" "$prefix-clamd" > /dev/null 2>&1 || true
	[ "${CI_DOTENV:-}" != 1 ] || rm -f .env
	exit 0
fi
[ "${1:-}" = up ] || {
	echo 'usage: ci-datastores.sh up|down' >&2
	exit 2
}

integration=false
compgen -G 'test/integration/*.itest.mts' > /dev/null && integration=true
mongo=false
if [ -f test/migrations.test.mjs ] || { $integration && grep -q '^MONGO_TEST_DB=' env; }; then mongo=true; fi

if ! $integration && ! $mongo; then
	echo 'ci-datastores: no suite of this package needs a datastore.'
	exit 0
fi

# Sets `value` to a new masked password.
new_password() {
	value="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
	echo "::add-mask::$value"
}

setting() {
	echo "$1=$2" >> "${GITHUB_ENV:?}"
}

# wait_for <container> <what> <command...>
wait_for() {
	local container="$1" what="$2" _
	shift 2
	for _ in $(seq 1 180); do
		"$@" > /dev/null 2>&1 && return 0
		sleep 1
	done
	echo "ci-datastores: $what" >&2
	docker logs --tail 50 "$container" >&2 || true
	exit 1
}

if $mongo; then
	name=''
	[ ! -f env ] || name="$(sed -n 's/^MONGO_TEST_DB=//p' env | tail -n 1)"
	name="${name:-ciTest}"

	# A replica set with authentication needs a key file, made inside the container and owned by the server's user.
	boot='head -c 756 /dev/urandom | base64 > /tmp/keyfile && chmod 400 /tmp/keyfile && chown mongodb:mongodb /tmp/keyfile &&
		exec docker-entrypoint.sh mongod --replSet rs0 --keyFile /tmp/keyfile --bind_ip_all'
	for attempt in $(seq 1 10); do
		port=$((12000 + RANDOM % 1000))
		docker run -d --name "$prefix-mongo" -p "127.0.0.1:$port:27017" -e GLIBC_TUNABLES=glibc.pthread.rseq=1 --entrypoint bash "$MONGO_IMAGE" -c "$boot" > /dev/null && break
		docker rm -f "$prefix-mongo" > /dev/null 2>&1 || true
		if [ "$attempt" = 10 ]; then
			echo 'ci-datastores: MongoDB did not start on any port' >&2
			exit 1
		fi
	done

	mongo_eval() {
		docker exec "$prefix-mongo" mongosh --quiet --eval "$1"
	}
	wait_for "$prefix-mongo" 'MongoDB never answered' mongo_eval 'db.adminCommand({ ping: 1 })'
	mongo_eval "rs.initiate({ _id: 'rs0', members: [{ _id: 0, host: '127.0.0.1:27017' }] })" > /dev/null
	wait_for "$prefix-mongo" 'no primary was elected' mongo_eval 'quit(db.hello().isWritablePrimary ? 0 : 1)'

	new_password
	root_password="$value"
	new_password
	owner_password="$value"
	new_password
	rw_password="$value"
	# The passwords go in through the environment: as part of --eval they would show in the process list of the host.
	CI_ROOT_PWD="$root_password" CI_OWNER_PWD="$owner_password" CI_RW_PWD="$rw_password" \
		docker exec -e CI_ROOT_PWD -e CI_OWNER_PWD -e CI_RW_PWD "$prefix-mongo" mongosh --quiet --eval "
		const admin = db.getSiblingDB('admin')
		admin.createUser({ user: 'ciRoot', pwd: process.env.CI_ROOT_PWD, roles: [{ role: 'root', db: 'admin' }] })
		admin.auth('ciRoot', process.env.CI_ROOT_PWD)
		const target = db.getSiblingDB('$name')
		target.createUser({ user: 'ciOwner', pwd: process.env.CI_OWNER_PWD, roles: [{ role: 'dbOwner', db: '$name' }] })
		target.createUser({ user: 'ciRw', pwd: process.env.CI_RW_PWD, roles: [{ role: 'readWrite', db: '$name' }] })
	" > /dev/null

	# directConnection: the one member announces its port inside the container, not the published one.
	setting MONGO_TEST_CONN_STRING "mongodb://127.0.0.1:$port/$name?directConnection=true"
	setting MONGO_TEST_URL ''
	setting MONGO_TEST_AUTH_ADMIN "$name"
	setting MONGO_TEST_DB "$name"
	setting MONGO_TEST_UDBOWNER ciOwner
	setting MONGO_TEST_PWDDBOWNER "$owner_password"
	setting MONGO_TEST_UDBRW ciRw
	setting MONGO_TEST_PWDDBRW "$rw_password"
fi

$integration || exit 0

# A cluster node tells its clients the address to reach it on, so each node's port is the same inside and outside.
new_password
admin_password="$value"
for attempt in $(seq 1 10); do
	base=$((12000 + (RANDOM % 99) * 10))
	# The password goes in through the environment: an argument would stay in the process list of the host for the whole job.
	REDIS_ADMIN_PASSWORD="$admin_password" docker run -d --name "$prefix-redis" -e REDIS_ADMIN_PASSWORD \
		-p "127.0.0.1:$((base + 1)):$((base + 1))" -p "127.0.0.1:$((base + 2)):$((base + 2))" -p "127.0.0.1:$((base + 3)):$((base + 3))" \
		"$REDIS_IMAGE" sh -c '
			for i in 1 2 3; do
				port=$(($0 + i))
				redis-server --port "$port" --bind 0.0.0.0 --protected-mode no --cluster-enabled yes --cluster-announce-ip 127.0.0.1 \
					--cluster-config-file "/data/nodes-$port.conf" --cluster-node-timeout 5000 --appendonly no --save "" \
					--requirepass "$REDIS_ADMIN_PASSWORD" --masterauth "$REDIS_ADMIN_PASSWORD" &
			done
			wait
		' "$base" > /dev/null && break
	docker rm -f "$prefix-redis" > /dev/null 2>&1 || true
	if [ "$attempt" = 10 ]; then
		echo 'ci-datastores: Redis did not start on any ports' >&2
		exit 1
	fi
done

redis_admin() {
	REDISCLI_AUTH="$admin_password" docker exec -e REDISCLI_AUTH "$prefix-redis" redis-cli -p "$@"
}
node_answers() {
	redis_admin "$1" ping | grep -qx PONG
}
cluster_is_ok() {
	redis_admin "$1" cluster info | grep -q 'cluster_state:ok'
}
for i in 1 2 3; do
	wait_for "$prefix-redis" "Redis node $i never answered" node_answers "$((base + i))"
done
REDISCLI_AUTH="$admin_password" docker exec -e REDISCLI_AUTH "$prefix-redis" \
	redis-cli --cluster create "127.0.0.1:$((base + 1))" "127.0.0.1:$((base + 2))" "127.0.0.1:$((base + 3))" \
	--cluster-replicas 0 --cluster-yes > /dev/null

new_password
user_password="$value"
for i in 1 2 3; do
	wait_for "$prefix-redis" 'the cluster never reached cluster_state:ok' cluster_is_ok "$((base + i))"
	# ACLs are per node. The keys are held to the namespace the integration suites use.
	# The password is the last rule and goes in on stdin (-x): as an argument it would show in the process list of the host.
	answer="$(printf '%s' ">$user_password" | REDISCLI_AUTH="$admin_password" docker exec -i -e REDISCLI_AUTH "$prefix-redis" \
		redis-cli -p "$((base + i))" -x ACL SETUSER itest reset on '~marketplaceDev:itest:*' '&*' '+@all')"
	[ "$answer" = OK ] || {
		echo "ci-datastores: ACL SETUSER failed on node $i" >&2
		exit 1
	}
done

# The committed template supplies every other variable a service refuses to boot without, as on a fresh checkout.
# Real environment variables win over it: dotenv never overwrites one.
cp env .env
setting CI_DOTENV 1
setting REDIS_IS_CLUSTER 1
setting REDIS_USERNAME itest
setting REDIS_PASSWORD "$user_password"
for i in 1 2 3; do
	setting "REDIS_DB${i}_HOST" 127.0.0.1
	setting "REDIS_DB${i}_PORT" "$((base + i))"
done
mkdir -p "${RUNNER_TEMP:?}/upload" "${RUNNER_TEMP:?}/static"
setting UPLOAD_DIR "$RUNNER_TEMP/upload"
setting STATIC_FOLDER "$RUNNER_TEMP/static"

# The image carries its own signature database. The daemon needs no network: it answers on a socket in a folder of the job.
if grep -rq 'initClamScan(' src; then
	socket_dir="${RUNNER_TEMP:?}/clamd"
	mkdir -p "$socket_dir"
	docker run -d --name "$prefix-clamd" --network none -v "$socket_dir:/socket" --entrypoint sh "$CLAMAV_IMAGE" -c '
		printf "%s\n" "LocalSocket /socket/clamd.ctl" "LocalSocketMode 666" "User root" > /tmp/ci-clamd.conf
		exec clamd --foreground --config-file=/tmp/ci-clamd.conf' > /dev/null
	clamd_answers() {
		python3 -I -c 'import socket, sys
peer = socket.socket(socket.AF_UNIX)
peer.settimeout(5)
peer.connect(sys.argv[1])
peer.sendall(b"zPING\0")
sys.exit(0 if peer.recv(16).startswith(b"PONG") else 1)' "$socket_dir/clamd.ctl"
	}
	wait_for "$prefix-clamd" 'clamd never answered' clamd_answers
	setting CLAMD_SOCKET "$socket_dir/clamd.ctl"
fi

$mongo || exit 0

# The integration suites replay the migrations of marketplace-db-setup, with that repository's own dependencies.
checkout="$RUNNER_TEMP/marketplace-db-setup"
rm -rf "${checkout:?}"
git clone --quiet --depth 1 "${GITHUB_SERVER_URL:?}/${GITHUB_REPOSITORY_OWNER:?}/marketplace-db-setup.git" "$checkout"
(cd "$checkout" && yarn install --immutable)
setting MARKETPLACE_DB_SETUP_DIR "$checkout"
