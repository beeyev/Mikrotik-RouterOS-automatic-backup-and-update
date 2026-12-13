# Script name: BackupAndUpdate
#
# SCRIPT INFORMATION
#
# Script:  Mikrotik RouterOS automatic backup & update
# Version: 26.11.29
# Created: 07/08/2018
# Updated: 29/11/2026
# Author:  Alexander Tebiev
# Website: https://github.com/beeyev
# You can contact me by e-mail at tebiev@mail.com
#
# IMPORTANT!
# Supported RouterOS versions: v6.49.19 and newer v6, v7.23 and newer. On older ones the script stops.
# The script must be saved as `BackupAndUpdate`, the update cycle runs it by that name after a reboot.
#
# --- MODIFY THIS SECTION AS NEEDED ---
# Notification e-mail
# (Make sure you have configured Email settings in Tools -> Email)
:local emailAddress "yourmail@example.com"

# Script mode, possible values: backup, osupdate, osnotify.
# backup    -   Creates backups and sends them on every run.
#
# osupdate  -   Installs new RouterOS if available and creates backups before/after update.
#               Sends email only when an update is found.
#
# osnotify  -   Sends email only if a new RouterOS update is found (no backups)
:local scriptMode "osupdate"

# Additional parameter if you set `scriptMode` to `osupdate` or `osnotify`
# Set `true` if you want the script to perform backup every time its fired, whatever script mode is set.
:local forceBackup false

# What to back up, possible values: full, export, both.
# full    -   System binary backup. Restores the whole configuration on the same device.
# export  -   Configuration export (.rsc), a readable script of commands.
# both    -   Both files.
:local backupContent "both"

# Backup encryption password, no encryption if no password.
# The config export (.rsc) contains this script, password included, and every user with the `read`
# policy can see the script source. Keep the password in a disabled PPP secret instead, RouterOS hides
# it from users and exports without the `sensitive` policy:
#   /ppp secret add name=bkpupd-backup-password password="..." disabled=yes comment="BackupAndUpdate: backup password, not a login"
# When the secret named by `backupPasswordSecret` exists, the script uses it and ignores `backupPassword`.
# The script and the scheduler task that runs it then need the `sensitive` policy.
:local backupPassword ""
:local backupPasswordSecret "bkpupd-backup-password"

# If true, passwords and keys will be included in the exported config (.rsc) in plain text.
:local sensitiveDataInConfig false

## Update channel. Possible values: stable, long-term, testing, development
:local updateChannel "stable"

# Installs patch updates only (scriptMode = "osupdate").
# Works for `stable` and `long-term` channels.
# Updates only if MAJOR.MINOR match (e.g. 7.23.1 -> 7.23.4 allowed, 7.24 skipped).
# Sends info if a newer (non-patch) version is found.
:local installOnlyPatchUpdates false

# Allows installing a new major version (scriptMode = "osupdate"), v6 to v7
:local allowMajorUpgrade false

# Include public IP info in email if set to true
:local detectPublicIpAddress true

# Services that answer with the bare public IPv4 address. The fallback is asked only when the first one fails.
:local publicIpService "https://ipv4.mikrotik.ovh/"
:local publicIpServiceFallback "https://api.ipify.org/"

## Allow anonymous statistics collection. (script mode and generic non-sensitive device info)
:local anonStats true

#  !!! DO NOT EDIT BELOW THIS LINE UNLESS YOU KNOW WHAT YOU'RE DOING !!!

:local scriptVersion "26.11.29"

#Script messages prefix
:local SMP "Bkp&Upd:"

:local exitErrorMessage "$SMP script stopped due to an error. Please check logs for more details."

# Startup task that carries an update cycle across reboots. Its comment holds the cycle state:
# bkpupd,<format>,<phase>,<fromOs>,<toOs>[,<expectedRouterboot>]
:local bootTaskName "BKPUPD-NEXT-BOOT-TASK"

:log info "\n\n$SMP Script \"Mikrotik RouterOS automatic backup & update\" v.$scriptVersion started."
:log info "$SMP Script Mode: `$scriptMode`, Update channel: `$updateChannel`, Force backup: `$forceBackup`, Install only patch updates: `$installOnlyPatchUpdates`, Backup content: `$backupContent`"

## vv FUNCTIONS vv ##

# Turns a version string into one number that compares the way versions do:
# 6.49.23 < 7.23beta2 < 7.23rc1 < 7.23 < 7.23.1. RouterBOOT versions use the same format.
# Layout: major, minor (3 digits), patch (3), stage (1), prerelease number (3),
# so (number / 10000000) is the major.minor part.
# :put [$FuncVersionNum "7.23.1"]  # Output: 70230012000
:local FuncVersionNum do={
    :local ver [:tostr $1]
    :local stage 2
    :local stageNum 0
    :local tags {"beta"; "rc"}
    :for i from=0 to=1 do={
        :local pos [:find $ver ($tags->$i)]
        :if ([:len $pos] > 0) do={
            :set stage $i
            :set stageNum [:tonum ("0" . [:pick $ver ($pos + [:len ($tags->$i)]) [:len $ver]])]
            :set ver [:pick $ver 0 $pos]
        }
    }

    # The padding turns 7.23 into 7.23.0, only the first three parts are read
    :local rest ($ver . ".0.0.")
    :local num 0
    :for i from=1 to=3 do={
        :local dot [:find $rest "."]
        :set num ($num * 1000 + [:tonum ("0" . [:pick $rest 0 $dot])])
        :set rest [:pick $rest ($dot + 1) [:len $rest]]
    }

    :return (($num * 10 + $stage) * 1000 + $stageNum)
}

# Creates the backup files selected by `content` and returns their names. On a failure it removes
# the files of this set and raises an error.
# :put [$FuncCreateBackups baseName="daily" content="both" password="" sensitive=false osMajor=7]
:local FuncCreateBackups do={
    :local SMP "Bkp&Upd:"
    :local files [:toarray ""]

    :do {
        :if ($content != "export") do={
            :set files ($files, "$baseName.backup")
            :if ([:len $password] = 0) do={
                :log info "$SMP creating system backup without password: `$baseName.backup`"
                /system backup save dont-encrypt=yes name=$baseName
            } else={
                :log info "$SMP creating system backup with password: `$baseName.backup`"
                /system backup save encryption=aes-sha256 password=$password name=$baseName
            }
        }

        :if ($content != "full") do={
            :set files ($files, "$baseName.rsc")
            # v6 exports sensitive data by default, v7 needs `show-sensitive`. v6 rejects the whole
            # script at parse time when it sees that flag, so the command stays in a string.
            :local exportCmd "/export compact hide-sensitive terse file=\$baseName"
            :if ($sensitive = true and $osMajor = 6) do={ :set exportCmd "/export compact terse file=\$baseName" }
            :if ($sensitive = true and $osMajor >= 7) do={ :set exportCmd "/export compact show-sensitive terse file=\$baseName" }
            :log info "$SMP exporting config, sensitive data: `$sensitive`: `$baseName.rsc`"
            :local exportFunc [:parse $exportCmd]
            $exportFunc baseName=$baseName
        }

        # v6 `/export file=` can return before the file is listed, so wait up to 10 s for it
        :foreach fileName in=$files do={
            :local size 0
            :local tries 0
            :while ($size = 0 and $tries < 10) do={
                :do { :set size [/file get [/file find name=$fileName] size] } on-error={}
                :if ($size = 0) do={ :delay 1s }
                :set tries ($tries + 1)
            }
            :if ($size > 0) do={
                :log info "$SMP backup file saved: `$fileName`, $size bytes"
            } else={
                :log error "$SMP backup file was not created or is empty: `$fileName`"
                :error "backup file missing"
            }
        }
    } on-error={
        :log error "$SMP backup failed, removing the files of this backup set"
        :foreach fileName in=$files do={ :do { /file remove [find name=$fileName] } on-error={} }
        :error "backup failed"
    }

    :return $files
}

# Sends an e-mail and returns true only when RouterOS reports it delivered. `last-status` is
# shared by every sender. v6 sends in the background and never raises an error, v7 blocks and
# raises one on failure. So wait up to 60 s for an earlier mail, send, then wait up to 60 s for
# ours. Attachments must stay until then.
# :put [$FuncSendEmail to="admin@example.com" subject="Test" body="It works" files=""]
:local FuncSendEmail do={
    :local SMP "Bkp&Upd:"
    :local isSent true
    :local status [/tool e-mail get last-status]
    :local waited 0

    :log info "$SMP Attempting to send email to `$to`"
    :while (($status = "resolving-dns" or $status = "in-progress") and $waited < 60) do={
        :delay 1s
        :set waited ($waited + 1)
        :set status [/tool e-mail get last-status]
    }
    :if ($status = "resolving-dns" or $status = "in-progress") do={
        :log error "$SMP Email not sent: a previous send did not complete after 60 seconds"
        :return false
    }

    :do {
        /tool e-mail send to=$to subject=$subject body=$body file=$files
    } on-error={
        :set isSent false
    }

    :set status [/tool e-mail get last-status]
    :set waited 0
    :while (($status = "resolving-dns" or $status = "in-progress") and $waited < 60) do={
        :delay 1s
        :set waited ($waited + 1)
        :set status [/tool e-mail get last-status]
    }

    :if ($isSent and $status = "succeeded") do={
        :log info "$SMP Email successfully sent to `$to`"
        :return true
    }
    :log error "$SMP Email failed to send. Status: `$status`. Check logs for more details and verify email settings."
    :return false
}

# Returns the public IPv4 address from the first of `urls` that answers with one, or "not-detected"
:local FuncPublicIp do={
    :local SMP "Bkp&Upd:"
    :foreach url in=$urls do={
        :if ([:len $url] > 0) do={
            :local answer ""
            :do { :set answer ([/tool fetch url=$url output=user as-value]->"data") } on-error={}
            # Trim new line
            :set answer [:pick $answer 0 [:find ($answer . "\n") "\n"]]
            :if ([:typeof [:toip $answer]] = "ip" and [:tostr [:toip $answer]] = $answer) do={
                :return $answer
            }
            :log warning "$SMP Failed to detect public IP using service: `$url`"
        }
    }
    :return "not-detected"
}

## ^^ FUNCTIONS ^^ ##


#
# Initial validation
#

# The startup task runs this source with bkpupdBoot=true. Unlike a global, the argument reaches
# no other copy of the script, such as one started by the user's own startup task.
:local isBootRun ([:tostr $bkpupdBoot] = "true")

# A second copy would race this one on the startup task and on the shared e-mail status.
# The boot run is not a script job, so it is not counted. A normal run beside it installs
# nothing while the cycle is pending.
:if (!$isBootRun and [:len [/system script job find where script="BackupAndUpdate"]] > 1) do={
    :log error "$SMP Another copy of the script is already running. Script stopped."
    :error $exitErrorMessage
}

:if ([:len $emailAddress] < 3) do={
    :log error ("$SMP Parameter `\$emailAddress` is not set, or contains invalid value. Script stopped.")
    :error $exitErrorMessage
}

:if ($scriptMode != "backup" and $scriptMode != "osupdate" and $scriptMode != "osnotify") do={
    :log error ("$SMP Script parameter `\$scriptMode` is not set, or contains invalid value: `$scriptMode`. Script stopped.")
    :error $exitErrorMessage
}

:if ($updateChannel != "stable" and $updateChannel != "long-term" and $updateChannel != "testing" and $updateChannel != "development") do={
    :log error ("$SMP Script parameter `\$updateChannel` is not set, or contains invalid value: `$updateChannel`. Script stopped.")
    :error $exitErrorMessage
}

:if ($backupContent != "full" and $backupContent != "export" and $backupContent != "both") do={
    :log error ("$SMP Script parameter `\$backupContent` contains invalid value: `$backupContent`. Script stopped.")
    :error $exitErrorMessage
}

:if ($backupContent != "full" and [:len $backupPassword] > 0) do={
    :log warning "$SMP the config export contains this script, so it carries `backupPassword` in plain text. Keep the password in the PPP secret `$backupPasswordSecret` and leave `backupPassword` empty, or use backupContent `full`."
}

# Without the `sensitive` policy RouterOS returns the secret's password empty or masked, never the
# real one, so a backup is never encrypted with the mask
:local secretId [/ppp secret find where name=$backupPasswordSecret]
:if ([:len $secretId] > 0) do={
    :local secretPassword ""
    :do { :set secretPassword [/ppp secret get $secretId password] } on-error={}
    :if (([:len $secretPassword] = 0) or ($secretPassword ~ "^\\*+\$")) do={
        :log error ("$SMP PPP secret `$backupPasswordSecret` exists, but its password could not be read. The script and the task that runs it need the `sensitive` policy. Script stopped.")
        :error $exitErrorMessage
    }
    :set backupPassword $secretPassword
    :log info "$SMP backup password read from PPP secret `$backupPasswordSecret`"
    :if ($backupContent != "full" and $sensitiveDataInConfig = true) do={
        :log warning "$SMP sensitiveDataInConfig is true, so the config export carries the backup password from the PPP secret in plain text."
    }
}

:if ($scriptMode = "osupdate" and $installOnlyPatchUpdates = true and $updateChannel != "stable" and $updateChannel != "long-term") do={
    :log error ("$SMP Patch-only updates enabled, but update channel `$updateChannel` is invalid. Only `stable` and `long-term` are supported. Script stopped")
    :error $exitErrorMessage
}

# The update cycle restarts the script by name after a reboot
:if ($scriptMode = "osupdate" and [:len [/system script find name="BackupAndUpdate"]] = 0) do={
    :log error ("$SMP In `osupdate` mode the script must be saved as `BackupAndUpdate`. Script stopped.")
    :error $exitErrorMessage
}

# `installed-version` is the bare version on v6 and v7. `/system resource get version` adds
# the build channel before 7.25 only, and that label can differ from the configured channel
:local osVersion [/system package update get installed-version]
:local osNum [$FuncVersionNum $osVersion]
:local osMajor [:tonum [:pick $osVersion 0 [:find $osVersion "."]]]

:if ($osNum < [$FuncVersionNum "6.49.19"] or ($osMajor >= 7 and $osNum < [$FuncVersionNum "7.23"])) do={
    :log error ("$SMP RouterOS v$osVersion is not supported, the script needs v6.49.19 or newer v6, or v7.23 or newer. Script stopped.")
    :error $exitErrorMessage
}

# The SMTP server property is `server` on v7 and `address` on v6. An empty one reads as 0.0.0.0
:local emailServer ""
:do { :set emailServer [/tool e-mail get server] } on-error={ :set emailServer [/tool e-mail get address] }
:if ([:tostr $emailServer] = "0.0.0.0") do={
    :log error ("$SMP Email server address is not correct: `$emailServer`, check `Tools -> Email`. Script stopped.")
    :error $exitErrorMessage
}
:if ([:len [/tool e-mail get from]] < 3) do={
    :log error ("$SMP Email configuration FROM address is not correct: `$[/tool e-mail get from]`, check `Tools -> Email`. Script stopped.")
    :error $exitErrorMessage
}

# CHR and x86 have no RouterBOARD and no RouterBOOT to upgrade. CHR reports false on v6 and has no such property on v7
:local isRouterboard false
:do { :set isRouterboard ([/system routerboard get routerboard] = true) } on-error={}

#
# Update cycle state
#

:local bootTask [/system scheduler find name=$bootTaskName]
:local bootTaskComment ""
:if ([:len $bootTask] > 0) do={ :set bootTaskComment [/system scheduler get $bootTask comment] }
:local cycle [:toarray $bootTaskComment]
:local isCycleValid (($cycle->0) = "bkpupd" and ($cycle->1) = "1" and [:len $cycle] >= 5 and (($cycle->2) = "await-os" or ($cycle->2) = "await-routerboot"))
:local fromOs ($cycle->3)
:local toOs ($cycle->4)

# A disabled task never finishes its cycle, and one without known state (an older version of
# this script, or edited) cannot. Left in place, either would block updates for good.
:if ([:len $bootTask] > 0 and (!$isCycleValid or [/system scheduler get $bootTask disabled])) do={
    :log warning "$SMP The startup task `$bootTaskName` is disabled or holds no update cycle state this script knows: `$bootTaskComment`. Removing it, continuing as a normal run."
    :do { /system scheduler remove $bootTask } on-error={}
    :set bootTask [:toarray ""]
    :set isBootRun false
}

# The task is removed when its cycle ends. If a normal run still finds it, the reboot has not
# happened yet. The next boot finishes that cycle, so leave the task alone and install nothing
# until then.
:local isCyclePending (!$isBootRun and [:len $bootTask] > 0)
:if ($isCyclePending) do={
    :log warning "$SMP An update cycle is unfinished, startup task `$bootTaskName` exists: `$bootTaskComment`. It finishes after the next reboot. No RouterOS update will be installed until then."
}

# What this run does: `run` is a normal run, `report` finishes an update cycle,
# `routerboot` reboots once more to start the upgraded RouterBOOT
:local phase "run"

# After an update reboot: check the installed RouterOS, then upgrade RouterBOOT if the new
# RouterOS brought a newer one. The report follows below.
:local isOsUpdated false
:local routerbootStatus "not applicable, the device has no RouterBOOT"
:local isRouterbootOk true
:if ($isBootRun) do={
    :set phase "report"
    :log info "$SMP Continuing the update cycle after a reboot: `$bootTaskComment`, installed RouterOS: `v$osVersion`"

    # The startup task fires at uptime 10-35 s. A RouterBOOT reboot that early in the first boot
    # of new RouterOS was logged as unclean on a hAP. Without an RTC the clock is wrong for about a
    # minute, and DNS answered only at uptime 30-38 s. Two minutes covers all three.
    :log info "$SMP Waiting for 2 minutes of uptime, so the system, clock and DNS are ready"
    :while ([/system resource get uptime] < 2m) do={ :delay 5s }

    # `install` takes the newest release at the moment it runs, not necessarily the one checked
    :set isOsUpdated ($osNum > [$FuncVersionNum $fromOs])

    :if ($isRouterboard and $isOsUpdated) do={
        :local fwCurrent [/system routerboard get current-firmware]
        :local fwUpgrade [/system routerboard get upgrade-firmware]

        :if (($cycle->2) = "await-routerboot") do={
            :if ($fwCurrent = ($cycle->5)) do={
                :set routerbootStatus "upgraded to v$fwCurrent"
            } else={
                :set routerbootStatus "expected v$($cycle->5) after the upgrade, but the device runs v$fwCurrent"
                :set isRouterbootOk false
            }
        } else={
            :if ([$FuncVersionNum $fwUpgrade] > [$FuncVersionNum $fwCurrent]) do={
                # With auto-upgrade=yes RouterOS has already flashed it during this boot, yet
                # current-firmware changes only after a reboot. 7.26 then refuses the upgrade as
                # "already up to date", so reboot whatever it says. The check after the reboot decides.
                :log info "$SMP Upgrading RouterBOOT from v$fwCurrent to v$fwUpgrade"
                :do { /system routerboard upgrade } on-error={
                    :log info "$SMP /system routerboard upgrade failed, RouterOS may have flashed it at boot already (auto-upgrade)"
                }
                /system scheduler set $bootTask comment=("bkpupd,1,await-routerboot," . $fromOs . "," . $toOs . "," . $fwUpgrade)
                :log info "$SMP Rebooting to activate RouterBOOT v$fwUpgrade"
                :set phase "routerboot"
                /system reboot
            } else={
                :set routerbootStatus "v$fwCurrent, no upgrade needed"
            }
        }
    }
}

#
# Device information, read after the wait so the report shows the updated device
#

:local rawTime [/system clock get time]
:local rawDate [/system clock get date]

# Current time in specific format `hh-mm-ss`
:local currentTime ([:pick $rawTime 0 2] . "-" . [:pick $rawTime 3 5] . "-" . [:pick $rawTime 6 8])

# v7 prints the date as `2026-11-26`, v6 as `nov/26/2026`, which becomes `2026-11-26` here
:local currentDate $rawDate
:if ([:len [:tonum [:pick $rawDate 0 1]]] = 0) do={
    :local month ([:find "janfebmaraprmayjunjulaugsepoctnovdec" [:pick $rawDate 0 3]] / 3 + 1)
    :if ($month < 10) do={ :set month ("0" . $month) }
    :set currentDate ([:pick $rawDate 7 11] . "-" . $month . "-" . [:pick $rawDate 4 6])
}

:local backupNameTemplate     ("backup_v" . $osVersion . "_" . $updateChannel . "_" . $currentDate . "-" . $currentTime)
:local backupNameBeforeUpdate ("backup_before_update_" . $backupNameTemplate)
:local backupNameAfterUpdate  ("backup_after_update_" . $backupNameTemplate)

:local deviceBoardName      [/system resource get board-name]
:local deviceIdentityName   [/system identity get name]
:local deviceRbModel        "CloudHostedRouter"
:local deviceRbSerialNumber "--"
:local deviceRbCurrentFw    "--"
:if ($isRouterboard) do={
    :set deviceRbModel        [/system routerboard get model]
    :set deviceRbSerialNumber [/system routerboard get serial-number]
    :set deviceRbCurrentFw    [/system routerboard get current-firmware]
}

:local mailSubjectPrefix "$SMP Device - `$[:pick $deviceIdentityName 0 18]`"
:local mailBodyCopyright "Mikrotik RouterOS automatic backup & update (ver. $scriptVersion) \r\nhttps://github.com/beeyev/Mikrotik-RouterOS-automatic-backup-and-update"
:local changelogUrl      "Check RouterOS changelog: https://mikrotik.com/download/changelogs/"

:local mailBodyDeviceInfo "Device information:\r\n---------------------"
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nName: $deviceIdentityName")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nModel: $deviceRbModel")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nBoard: $deviceBoardName")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nSerial number: $deviceRbSerialNumber")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nRouterOS version: v$[/system resource get version]")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nBuild time: $[/system resource get build-time]")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nRouterboard FW: $deviceRbCurrentFw")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nDevice date-time: $rawDate $rawTime ($[/system clock get time-zone-name])")
:set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nUptime: $[/system resource get uptime]")

## IP address detection
:if ($phase != "routerboot" and $detectPublicIpAddress = true) do={
    :local publicIpAddress [$FuncPublicIp urls=({$publicIpService; $publicIpServiceFallback})]
    :set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nPublic IP address: $publicIpAddress")
    :log info "$SMP Public IP address detected: `$publicIpAddress`"
}

:if ($phase != "routerboot" and $anonStats = true) do={
    :local deviceMode "none"
    :if ($osMajor >= 7) do={
        :local deviceModeFunc [:parse ":return [/system device-mode get mode]"]
        :do { :set deviceMode [$deviceModeFunc] } on-error={}
    }
    :local query ("\?mode=" . $scriptMode . "&scriptver=" . $scriptVersion . "&updatechannel=" . $updateChannel . "&osver=" . $osVersion . "&phase=" . $phase . "&forcebackup=" . $forceBackup . "&onlypatchupdates=" . $installOnlyPatchUpdates . "&model=" . $deviceRbModel . "&deviceboard=" . $deviceBoardName . "&arch=" . [/system resource get architecture-name] . "&rb=" . $isRouterboard . "&content=" . $backupContent . "&devmode=" . $deviceMode . "&majorupgrade=" . $allowMajorUpgrade)
    :local statsQuery ""
    :for i from=0 to=([:len $query] - 1) do={
        :local char [:pick $query $i]
        :if ($char = " ") do={ :set char "%20" }
        :if ($char = "+") do={ :set char "%2B" }
        :set statsQuery ($statsQuery . $char)
    }
    :local url "https://ipv4.mikrotik.ovh/"
    :do { /tool fetch url=($url . $statsQuery) output=none as-value } on-error={}
}

## REPORT: the last run of an update cycle. Creates the after-update backup and sends the final report.
:if ($phase = "report") do={
    # Remove the task before the after-update backup. A backup that still holds it would start
    # this report again, with a fresh "Update completed" mail, whenever it is restored.
    :do { /system scheduler remove [find name=$bootTaskName] } on-error={ :log error "$SMP Could not remove the startup task `$bootTaskName`" }
    :local mailSubject $mailSubjectPrefix
    :local mailBody ""
    :local mailAttachments [:toarray ""]

    :if ($isOsUpdated) do={
        :log info "$SMP Successfully verified new RouterOS version: from `v$fromOs` to `v$osVersion`"
        :set mailSubject ($mailSubject . " - Update completed")
        :set mailBody ("RouterOS upgrade process was completed\r\nRouterOS version: v.$fromOs -> v.$osVersion")
        :if ($osVersion != $toOs) do={
            :log warning "$SMP Installed RouterOS v$osVersion differs from the expected v$toOs"
            :set mailSubject ($mailSubject . " - Unexpected version v$osVersion")
            :set mailBody ($mailBody . "\r\nWARNING: expected v.$toOs, which the update check offered. The installer took the release available at install time.")
        }
        :set mailBody ($mailBody . "\r\nRouterboard firmware: $routerbootStatus\r\n$changelogUrl")
        :if (!$isRouterbootOk) do={
            :log warning "$SMP Routerboard firmware: $routerbootStatus"
            :set mailSubject ($mailSubject . " - Routerboard firmware check failed")
        }

        :do {
            :set mailAttachments [$FuncCreateBackups baseName=$backupNameAfterUpdate content=$backupContent password=$backupPassword sensitive=$sensitiveDataInConfig osMajor=$osMajor]
            :set mailSubject ($mailSubject . " - Backup created")
            :set mailBody ($mailBody . "\r\nBackups of the upgraded system are in the attachment of this email.")
        } on-error={
            :set mailSubject ($mailSubject . " - Backup failed")
            :set mailBody ($mailBody . "\r\nThe script failed to create backups of the upgraded system. Please check device logs for more details.")
        }
    } else={
        :log error "$SMP Failed to verify new RouterOS version: from `v$fromOs` to `v$toOs`, current: `v$osVersion`"
        :set mailSubject ($mailSubject . " - Update failed")
        :set mailBody "The script was unable to verify that the new RouterOS version was installed, target version: `v$toOs`, current version: `v$osVersion`\r\nCheck device logs for more details."
    }
    :set mailBody ($mailBody . "\r\n\r\n$mailBodyDeviceInfo\r\n\r\n$mailBodyCopyright")

    # Retry once: right after boot the mail server can still be unreachable. No backup file
    # outlives this run, so repeated failures cannot fill the storage.
    :local isMailSent [$FuncSendEmail to=$emailAddress subject=$mailSubject body=$mailBody files=$mailAttachments]
    :if (!$isMailSent) do={
        :log warning "$SMP Final report not sent, retrying in a minute"
        :delay 1m
        :set isMailSent [$FuncSendEmail to=$emailAddress subject=$mailSubject body=$mailBody files=$mailAttachments]
    }
    :foreach fileName in=$mailAttachments do={
        :do { /file remove [find name=$fileName] } on-error={ :log warning "$SMP Could not remove file `$fileName`" }
    }
    :if ($isMailSent) do={
        :log info "$SMP Final report email sent successfully, the update cycle is finished."
    } else={
        :log error "$SMP The update cycle is finished, but the final report email could not be sent. Its backup files were removed."
    }
}

## RUN: a normal run. Creates backups, checks for new RouterOS, sends email, and starts the update if needed.
:if ($phase = "run") do={
    :local routerOsVersionAvailable ""
    :local isNewOsUpdateAvailable false
    :local isOsNeedsToBeUpdated false
    :local isEmailNeedsToBeSent false

    :local mailSubjectPartAction ""
    :local mailPtBodyAction ""
    :local mailPtSubjectBackup ""
    :local mailPtBodyBackup ""
    :local mailAttachments [:toarray ""]

    # Checking for new version
    :if ($scriptMode = "osupdate" or $scriptMode = "osnotify") do={
        # v6 offers v7 on its `upgrade` channel only. Set through the variable: v7 has no such
        # channel and rejects the literal `channel=upgrade` when it parses the script.
        :if ($osMajor = 6 and $allowMajorUpgrade = true and $scriptMode = "osupdate" and $installOnlyPatchUpdates != true) do={
            :set updateChannel "upgrade"
        }
        :log info ("$SMP Setting update channel to `$updateChannel`")
        /system package update set channel=$updateChannel
        :log info ("$SMP Checking for new RouterOS version. Current installed version is: `$osVersion`")
        /system package update check-for-updates

        # The check can return before it has finished (PR #85), so poll for a final status
        :delay 2s
        :local packageUpdateStatus [/system package update get status]
        :local waited 0
        :while ($packageUpdateStatus != "New version is available" and $packageUpdateStatus != "System is already up to date" and $waited < 60) do={
            :delay 1s
            :set waited ($waited + 1)
            :set packageUpdateStatus [/system package update get status]
        }

        :set routerOsVersionAvailable [/system package update get latest-version]
        # RouterOS reports any other version as new, also an older one, such as long-term after stable
        :if ($packageUpdateStatus = "New version is available" and [$FuncVersionNum $routerOsVersionAvailable] <= $osNum) do={
            :set packageUpdateStatus "System is already up to date"
        }

        :if ($packageUpdateStatus = "New version is available") do={
            :log info ("$SMP New RouterOS version is available: `$routerOsVersionAvailable`")
            :set isNewOsUpdateAvailable true
            :set isEmailNeedsToBeSent true

            :set mailSubjectPartAction "New RouterOS available"
            :set mailPtBodyAction "New RouterOS version is available, current version: v$osVersion, new version: v$routerOsVersionAvailable. \r\n$changelogUrl"
        } else={
            :if ($packageUpdateStatus = "System is already up to date") do={
                :log info ("$SMP No new RouterOS version is available, the latest version is already installed: `v$osVersion`")

                :set mailSubjectPartAction "No os update available"
                :set mailPtBodyAction "No new RouterOS version is available, the latest version is already installed: `v$osVersion`"
            } else={
                :log error ("$SMP Failed to check for new RouterOS version. Package check status: `$packageUpdateStatus`")
                :set isEmailNeedsToBeSent true

                :set mailSubjectPartAction "Error unable to check new os version"
                :set mailPtBodyAction "An error occurred while checking for a new RouterOS version.\r\nStatus returned: `$packageUpdateStatus`\r\n\r\nPlease review the logs on the device for more details and verify internet connectivity."
            }
        }
    }

    # Checking if the script needs to install new os version. The first reason found is reported.
    :if ($scriptMode = "osupdate" and $isNewOsUpdateAvailable) do={
        :local newNum [$FuncVersionNum $routerOsVersionAvailable]
        :local newMajor [:tonum [:pick $routerOsVersionAvailable 0 [:find $routerOsVersionAvailable "."]]]
        :local skipReason ""

        :if ($newMajor != $osMajor and $allowMajorUpgrade != true) do={
            :set skipReason "it is a new major version, and `allowMajorUpgrade` is not enabled"
        }
        # A beta or rc build has a stage below 2 in the version number, see FuncVersionNum
        :if ($skipReason = "" and $installOnlyPatchUpdates = true and (($osNum / 1000) % 10) < 2) do={
            :set skipReason "the installed v$osVersion is a beta or rc build, and the script is set to install only patch updates of stable releases"
        }
        :if ($skipReason = "" and $installOnlyPatchUpdates = true and ($newNum / 10000000) != ($osNum / 10000000)) do={
            :set skipReason "it is not a patch update, and the script is set to install only patch updates"
        }
        :if ($skipReason = "" and $isCyclePending) do={
            :set skipReason "an earlier update cycle is unfinished, startup task `$bootTaskName` exists. Reboot the device to finish it"
        }

        :if ($skipReason = "") do={
            :log info "$SMP New RouterOS version will be installed. Current version: v$osVersion, new version: v$routerOsVersionAvailable"
            :set isOsNeedsToBeUpdated true
        } else={
            :log info "$SMP The script will not install v$routerOsVersionAvailable, because $skipReason"
            :set mailPtBodyAction ($mailPtBodyAction . "\r\nThis update will not be installed, because $skipReason.")
        }
    }

    # Checking If the script needs to create a backup
    :if ($forceBackup = true or $scriptMode = "backup" or $isOsNeedsToBeUpdated) do={
        :log info ("$SMP Starting backup process.")
        :set isEmailNeedsToBeSent true

        :local backupName $backupNameTemplate
        :if ($isOsNeedsToBeUpdated) do={
            :set backupName $backupNameBeforeUpdate
        }

        :do {
            :set mailAttachments [$FuncCreateBackups baseName=$backupName content=$backupContent password=$backupPassword sensitive=$sensitiveDataInConfig osMajor=$osMajor]
            :set mailPtSubjectBackup "Backup created"
            :set mailPtBodyBackup "System backups have been successfully created and attached to this email."
        } on-error={
            :if ($isOsNeedsToBeUpdated) do={
                :set isOsNeedsToBeUpdated false
                :set mailPtBodyAction ($mailPtBodyAction . "\r\nThis update will not be installed, because the backup failed.")
                :log warning "$SMP Backup creation failed, the update is canceled"
            }
            :set mailPtSubjectBackup "Backup failed"
            :set mailPtBodyBackup "The script failed to create backups. Please check device logs for more details."
        }

        :if ($isOsNeedsToBeUpdated) do={
            :set mailSubjectPartAction "Update preparation"
            :set mailPtBodyAction ($mailPtBodyAction . "\r\nThe update process for device '$deviceIdentityName' is scheduled to upgrade RouterOS from version v.$osVersion to version v.$routerOsVersionAvailable (Update channel: $updateChannel)")
            :set mailPtBodyAction ($mailPtBodyAction . "\r\nPlease note: The update will proceed only after a successful backup.")
            :set mailPtBodyAction ($mailPtBodyAction . "\r\nA final report with detailed information will be sent once the update process is completed.")
            :set mailPtBodyAction ($mailPtBodyAction . "\r\nIf you do not receive a second email within the next 30 minutes, there may be an issue. Please check your device logs for further information.")
        }
    }

    :if ($isEmailNeedsToBeSent) do={
        :log info "$SMP Preparing to send email..."
        :local mailSubject $mailSubjectPrefix
        :local mailBody ""

        :if ($mailSubjectPartAction != "") do={ :set mailSubject ($mailSubject . " - " . $mailSubjectPartAction) }
        :if ($mailPtSubjectBackup != "") do={ :set mailSubject ($mailSubject . " - " . $mailPtSubjectBackup) }
        :if ($mailPtBodyAction != "") do={ :set mailBody ($mailBody . $mailPtBodyAction . "\r\n\r\n") }
        :if ($mailPtBodyBackup != "") do={ :set mailBody ($mailBody . $mailPtBodyBackup . "\r\n\r\n") }
        :set mailBody ($mailBody . $mailBodyDeviceInfo . "\r\n\r\n" . $mailBodyCopyright)

        :if ([$FuncSendEmail to=$emailAddress subject=$mailSubject body=$mailBody files=$mailAttachments] != true and $isOsNeedsToBeUpdated) do={
            :set isOsNeedsToBeUpdated false
            :log error "$SMP The script will not proceed with the update process, because the email was not sent."
        }
    }

    :foreach fileName in=$mailAttachments do={
        :do { /file remove [find name=$fileName] } on-error={ :log warning "$SMP Could not remove file `$fileName`" }
    }

    :if ($isOsNeedsToBeUpdated) do={
        :log info "$SMP everything is ready to install new RouterOS, going to start the update process and reboot the device."
        :local cycleState ("bkpupd,1,await-os," . $osVersion . "," . $routerOsVersionAvailable)
        :local failReason "the startup task could not be created"
        :do {
            /system scheduler add name=$bootTaskName start-time=startup interval=0 comment=$cycleState on-event=":local run [:parse [/system script get [find name=\"BackupAndUpdate\"] source]]; \$run bkpupdBoot=true"

            # A download cut off on an earlier run can leave a partial package in `downloads/`, and then
            # `install` returns without a reboot on every run (issue #89). Start from a clean download.
            :do { /system package update cancel } on-error={}
            :do { /file remove [find where name~"^downloads/.+\\.npk\$"] } on-error={}

            :set failReason "the installer failed"
            /system package update install

            # v7 reboots before `install` returns, v6 returns after the download and reboots seconds
            # later. Still running after 2 minutes means nothing will be installed.
            :delay 2m
            :set failReason "the installer returned, but the device did not reboot"
            :error "no reboot"
        } on-error={
            :do { /system scheduler remove [find name=$bootTaskName] } on-error={}
            :local updateStatus [/system package update get status]
            :log error "$SMP Update failed: $failReason. Updater status: `$updateStatus`"
            $FuncSendEmail to=$emailAddress subject=($mailSubjectPrefix . " - Update failed") body=("The script did not install the new RouterOS version: $failReason.\r\nUpdater status: `$updateStatus`\r\nPlease check device logs for more details.") files=""
            :error $exitErrorMessage
        }
    }
}

:log info "$SMP the script has finished, phase: `$phase` \n\n"
