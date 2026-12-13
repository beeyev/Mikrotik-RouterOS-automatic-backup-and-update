# End-to-end tests of BackupAndUpdate.rsc on one fresh lab router. `make test` runs them on each router.
# RouterOS commands and log lines hold a literal $ and backticks, so single quotes are intended.
# shellcheck disable=SC2016

MAILPIT='http://mailpit:8025/api/v1'
SECRET='e2e-secret-4711'

setup_file() {
  ros "/ppp secret add name=e2e password=${SECRET}"
}

# The routers run one after the other, so each test can empty the shared inbox.
setup() {
  curl -fsS -X DELETE "${MAILPIT}/messages" >/dev/null
}

# RouterOS over SSH. The exit status says nothing about the command, so tests read the output.
ros() {
  timeout 300 lab ros "${ROUTER:?set ROUTER to routeros7 or routeros6}" "$1" | tr -d '\r'
}

# Loads the script with settings replaced, for example: load_script 'scriptMode "backup"'.
# anonStats is always off. Public IP detection is off, it needs the internet.
load_script() {
  local src setting
  src="$(<"${BATS_TEST_DIRNAME}/../../BackupAndUpdate.rsc")"
  for setting in 'anonStats false' 'detectPublicIpAddress false' "$@"; do
    # shellcheck disable=SC2001 # needs a line-anchored regex, ${src//} has none
    src="$(sed "s|^:local ${setting%% *} .*|:local ${setting}|" <<<"${src}")"
    grep -qxF ":local ${setting}" <<<"${src}"   # fails if the script has no such setting
  done
  lab script "${ROUTER}" <<<"${src}"
}

# Runs the script. $output gets the console output, $log the last lines the script logged.
run_script() {
  output="$(ros '/system script run BackupAndUpdate')"
  log="$(ros ':foreach i in=[/log find where topics~"script"] do={ :put [/log get $i message] }' | tail -n 40)"
  printf '%s\n--- log ---\n%s\n' "${output}" "${log}"   # bats shows it when the test fails
}

# Prints the only mail in Mailpit as JSON, fails if there is none or more than one. The script
# returns after the SMTP server accepts the mail, and Mailpit stores it before it accepts.
the_mail() {
  local id
  id="$(curl -fsS "${MAILPIT}/messages" | jq -er 'select(.messages_count == 1) | .messages[0].ID')" || return 1
  curl -fsS "${MAILPIT}/message/${id}"
}

attachment_names() {
  jq -r '[.Attachments[].FileName] | sort | join(" ")' <<<"$1"
}

# Prints the .rsc attachment of the mail JSON $1.
export_of() {
  local part
  part="$(jq -r '.Attachments[] | select(.FileName | endswith(".rsc")) | .PartID' <<<"$1")"
  curl -fsS "${MAILPIT}/message/$(jq -r .ID <<<"$1")/part/${part}"
}

@test "backup mode: one mail with .backup and .rsc, secret hidden, no files left" {
  load_script 'scriptMode "backup"'
  run_script
  [[ "${output}" != *rror* ]]
  mail="$(the_mail)"
  [[ "$(jq -r .Subject <<<"${mail}")" == *'Backup created'* ]]
  [[ "$(attachment_names "${mail}")" =~ ^backup_v[^\ ]+\.backup\ backup_v[^\ ]+\.rsc$ ]]
  rsc="$(export_of "${mail}")"
  [[ "${rsc}" == *'/ppp secret'* && "${rsc}" != *"${SECRET}"* ]]
  [ "$(ros ':put [:len [/file find where name~"^backup_"]]')" = 0 ]
}

@test "export only, sensitiveDataInConfig true: the export holds the secret" {
  load_script 'scriptMode "backup"' 'backupContent "export"' 'sensitiveDataInConfig true'
  run_script
  [[ "${output}" != *rror* ]]
  mail="$(the_mail)"
  [[ "$(attachment_names "${mail}")" =~ ^backup_v[^\ ]+\.rsc$ ]]
  [[ "$(export_of "${mail}")" == *"${SECRET}"* ]]
}

@test "backup password in PPP secret: encrypts the backup, the export leaves it out" {
  ros '/ppp secret add name=bkpupd-backup-password password=e2e-backup-pw disabled=yes'
  load_script 'scriptMode "backup"'
  run_script
  ros '/ppp secret remove [find name=bkpupd-backup-password]'
  [[ "${output}" != *rror* ]]
  [[ "${log}" == *'backup password read from PPP secret'* && "${log}" == *'creating system backup with password'* ]]
  rsc="$(export_of "$(the_mail)")"
  [[ "${rsc}" == *'bkpupd-backup-password'* && "${rsc}" != *'e2e-backup-pw'* ]]
}

@test "backup password in PPP secret, script without the sensitive policy: stops, sends nothing" {
  ros '/ppp secret add name=bkpupd-backup-password password=e2e-backup-pw disabled=yes'
  load_script 'scriptMode "backup"'
  ros '/system script set [find name=BackupAndUpdate] policy=ftp,read,write,policy,test'
  run_script
  ros '/ppp secret remove [find name=bkpupd-backup-password]'
  [[ "${output}" == *'script stopped due to an error'* ]]
  [[ "${log}" == *'password could not be read'* ]]
  [ "$(curl -fsS "${MAILPIT}/messages" | jq .messages_count)" -eq 0 ]
}

@test "invalid scriptMode: stops with the validation error, sends nothing" {
  load_script 'scriptMode "bogus"'
  run_script
  [[ "${output}" == *'script stopped due to an error'* ]]
  [[ "${log}" == *'invalid value: `bogus`'* ]]
  [ "$(curl -fsS "${MAILPIT}/messages" | jq .messages_count)" -eq 0 ]
}

# Needs MikroTik's update server. The pinned lab images are older than the current release,
# so the check always finds one. osnotify mode installs nothing.
@test "osnotify mode: mails 'New RouterOS available' without attachments" {
  load_script 'scriptMode "osnotify"'
  run_script
  [[ "${output}" != *rror* ]]
  mail="$(the_mail)"
  [[ "$(jq -r .Subject <<<"${mail}")" == *'New RouterOS available'* ]]
  [ "$(jq '.Attachments | length' <<<"${mail}")" -eq 0 ]
}

# Last, it replaces RouterOS. Needs MikroTik's update server: v7 takes the current stable release,
# v6 the current v7 through the `upgrade` channel.
@test "osupdate mode: installs the update, reboots, mails 'Update completed' with backups" {
  from="$(ros ':put [/system package update get installed-version]')"
  load_script 'scriptMode "osupdate"' 'allowMajorUpgrade true'
  ros '/system script run BackupAndUpdate'   # ends with the reboot
  # The run after the boot waits for 2 minutes of uptime, then sends the second mail.
  for _ in {1..120}; do
    (("$(curl -fsS "${MAILPIT}/messages" | jq .messages_count)" >= 2)) && break
    sleep 5
  done
  read -r to tasks files < <(ros ':put ([/system package update get installed-version] . " " . [:len [/system scheduler find]] . " " . [:len [/file find where name~"^backup_"]])')
  # fd 3 reaches the test report whether the test passes or fails, unlike plain output
  echo "# RouterOS ${from} -> ${to}" >&3
  ros ':foreach i in=[/log find where topics~"script"] do={ :put [/log get $i message] }' | tail -n 30
  mail="$(curl -fsS "${MAILPIT}/message/latest")"
  [[ "$(jq -r .Subject <<<"${mail}")" == *'Update completed - Backup created' ]]
  [[ "$(attachment_names "${mail}")" =~ ^backup_after_update_[^\ ]+\.backup\ backup_after_update_[^\ ]+\.rsc$ ]]
  [[ "${to}" == 7.* && "${to}" != "${from}" ]]
  [ "${tasks}" = 0 ] && [ "${files}" = 0 ]
}
