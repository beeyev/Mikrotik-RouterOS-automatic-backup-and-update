# Script name: BackupAndUpdate
#
# SCRIPT INFORMATION
#
# Script:  Mikrotik RouterOS automatic backup & update
# Version: 26.11.26
# Created: 07/08/2018
# Updated: 26/11/2026
# Author:  Alexander Tebiev
# Website: https://github.com/beeyev
# You can contact me by e-mail at tebiev@mail.com
#
# IMPORTANT!
# Supported RouterOS versions: v6.49 and newer v6, v7.23 and newer.
# The script must be saved as `BackupAndUpdate`, the update cycle runs it by that name after a reboot.
# Policies the script and its scheduler task need: ftp,read,write,policy,test,sensitive,reboot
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
#               Set `forceBackup` to true to always create backups, even without updates
#
# osnotify  -   Sends email only if a new RouterOS update is found (no backups)
#               Set `forceBackup` to always create backups on every run
:local scriptMode "osupdate"

# Additional parameter if you set `scriptMode` to `osupdate` or `osnotify`
# Set `true` if you want the script to perform backup every time its fired, whatever script mode is set.
:local forceBackup false

# What to back up, possible values: full, export, both.
# full    -   System backup (.backup), binary. Restores the whole configuration on the same device.
# export  -   Configuration export (.rsc), a readable script of commands.
# both    -   Both files.
:local backupContent "both"

# Backup encryption password, no encryption if no password.
# It protects the .backup file only. The .rsc export is plain text and contains this script,
# password included, so use backupContent "full" if the password must not travel by e-mail.
:local backupPassword ""

# If true, passwords and keys will be included in the exported config (.rsc) in plain text.
# Needs the `sensitive` policy, without it RouterOS silently leaves them out.
:local sensitiveDataInConfig false

## Update channel. Possible values: stable, long-term, testing, development
:local updateChannel "stable"

# Installs patch updates only (scriptMode = "osupdate").
# Works for `stable` and `long-term` channels.
# Updates only if MAJOR.MINOR match (e.g. 7.23.1 -> 7.23.4 allowed, 7.24 skipped).
# Sends info if a newer (non-patch) version is found.
:local installOnlyPatchUpdates false

# Allows installing a new major version (scriptMode = "osupdate"), for example v6 to v7 offered by
# the `testing` channel on v6. Only v7.23 or newer is installed. Read the MikroTik v7 upgrade notes first.
:local allowMajorUpgrade false

# Include public IP info in email if set to true
:local detectPublicIpAddress true

## Allow anonymous statistics collection. (script mode and generic non-sensitive device info)
## The IP detection service receives them, so it also sees the device's public IP address.
:local anonStats true

#  !!! DO NOT EDIT BELOW THIS LINE UNLESS YOU KNOW WHAT YOU'RE DOING !!!

:local scriptVersion "26.11.26"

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

# Creates the backup files selected by `content` and returns their names.
# Both commands return only when the file is written (checked on CHR and hAP, v6 and v7),
# so no delay is needed. On a failure it removes the files of this set and raises an error.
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
      :if ($sensitive != true) do={
        :log info "$SMP exporting config without sensitive data: `$baseName.rsc`"
        /export compact hide-sensitive terse file=$baseName
      } else={
        :log info "$SMP exporting config with sensitive data: `$baseName.rsc`"
        :if ($osMajor = 6) do={
          # v6 exports sensitive data by default
          /export compact terse file=$baseName
        } else={
          # v7 needs `show-sensitive`. v6 rejects the whole script at parse time when it sees
          # that flag, even in a branch that never runs, so it stays in a string until here.
          :local exportFunc [:parse "/export compact show-sensitive terse file=\$baseName"]
          $exportFunc baseName=$baseName
        }
      }
      # v7 can write an `#error exporting` line into the file and carry on, so a non-empty file
      # is not enough. Only a line start counts: the export also holds this script's source,
      # where that text appears too, but with its line breaks escaped. v6 has no such marker
      # and returns no contents for files this size.
      :if ($osMajor >= 7) do={
        :local exportText ""
        :do { :set exportText [/file get [/file find name="$baseName.rsc"] contents] } on-error={}
        :if ([:len [:find $exportText "\n#error exporting"]] > 0) do={
          :log error "$SMP the config export contains `#error exporting`: `$baseName.rsc`"
          :error "export incomplete"
        }
      }
    }

    :foreach fileName in=$files do={
      :local size 0
      :do { :set size [/file get [/file find name=$fileName] size] } on-error={}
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

# Sends an e-mail and returns true only when RouterOS reports it delivered.
# `last-status` is shared by every sender on the device. v6 sends in the background and never
# raises an error, v7 blocks until done and raises one on failure. So wait for any earlier
# mail first, send, then wait for ours, at most 60 s each. Attachments must stay until then.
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

# Returns the public IPv4 address, or "not-detected".
# `query` carries the anonymous statistics, if enabled, to the default service only.
:local FuncPublicIp do={
  :local SMP "Bkp&Upd:"
  :local services {"https://ipv4.mikrotik.ovh/"; "https://api.ipify.org/"}
  :local lastService 0
  :if ($withFallback = true) do={ :set lastService 1 }

  :for i from=0 to=$lastService do={
    :local url ($services->$i)
    :if ($i = 0) do={ :set url ($url . $query) }
    :local answer ""
    :do { :set answer ([/tool fetch url=$url output=user as-value]->"data") } on-error={}
    # The service ends its answer with a line break. :toip is lenient ("1.2.3" gives 1.2.0.3),
    # so the answer must come back unchanged from a round trip to count as an address.
    :set answer [:pick $answer 0 [:find ($answer . "\n") "\n"]]
    :if ([:typeof [:toip $answer]] = "ip" and [:tostr [:toip $answer]] = $answer) do={
      :return $answer
    }
    :if ($withFallback = true) do={
      :log warning "$SMP Failed to detect public IP using service: `$($services->$i)`"
    }
  }
  :return "not-detected"
}

## ^^ FUNCTIONS ^^ ##


#
# Initial validation
#

# Set by the startup task. It exists only after a reboot, so this run continues an update cycle.
:global bkpupdBoot
:local isBootRun ($bkpupdBoot = true)
:do { /system script environment remove [find name="bkpupdBoot"] } on-error={}

# A second copy would race this one on the startup task and on the shared e-mail status
:if ([:len [/system script job find where script="BackupAndUpdate"]] > 1) do={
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
# the build channel before 7.25 only, and that label can differ from the configured channel.
:local osVersion [/system package update get installed-version]
:local osNum [$FuncVersionNum $osVersion]
:local osMajor [:tonum [:pick $osVersion 0 [:find $osVersion "."]]]

:if ($osNum < [$FuncVersionNum "6.49"] or ($osMajor >= 7 and $osNum < [$FuncVersionNum "7.23"])) do={
  :log error ("$SMP RouterOS v$osVersion is not supported, the script needs v6.49 or newer v6, or v7.23 or newer. Script stopped.")
  :error $exitErrorMessage
}

# The SMTP server property is `address` on v6 and `server` on v7. An empty one reads as 0.0.0.0.
:local emailServer ""
:if ($osMajor = 6) do={
  :set emailServer [/tool e-mail get address]
} else={
  :set emailServer [/tool e-mail get server]
}
:if ([:tostr $emailServer] = "0.0.0.0") do={
  :log error ("$SMP Email server address is not correct: `$emailServer`, check `Tools -> Email`. Script stopped.")
  :error $exitErrorMessage
}
:if ([:len [/tool e-mail get from]] < 3) do={
  :log error ("$SMP Email configuration FROM address is not correct: `$[/tool e-mail get from]`, check `Tools -> Email`. Script stopped.")
  :error $exitErrorMessage
}

:if ([:len $backupPassword] > 0 and $backupContent != "full") do={
  :log warning "$SMP The .rsc export contains the source of this script, `backupPassword` included, in plain text. Use backupContent \"full\" to keep the password off the e-mail."
}

# CHR and x86 have no RouterBOARD and no RouterBOOT to upgrade. CHR reports false on v6 and has no such property on v7.
:local isRouterboard false
:do { :set isRouterboard ([/system routerboard get routerboard] = true) } on-error={}

#
# Update cycle state
#

:local bootTask [/system scheduler find name=$bootTaskName]
:local bootTaskComment ""
:local cycle [:toarray ""]
:if ([:len $bootTask] > 0) do={
  :set bootTaskComment [/system scheduler get $bootTask comment]
  :set cycle [:toarray $bootTaskComment]
}
:local isCycleValid (($cycle->0) = "bkpupd" and ($cycle->1) = "1" and [:len $cycle] >= 5 and (($cycle->2) = "await-os" or ($cycle->2) = "await-routerboot"))

:if ($isBootRun and !$isCycleValid) do={
  :log error "$SMP The startup task `$bootTaskName` holds no update cycle state this script knows: `$bootTaskComment`. Removing it. Script stopped."
  :do { /system scheduler remove $bootTask } on-error={}
  :error $exitErrorMessage
}

# The task is removed when its cycle ends. If a normal run still finds it, the reboot has not
# happened yet, or the task belongs to an older version of this script. Either way the next
# boot finishes that cycle, so leave the task alone and install nothing until then.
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
  :local fromOs ($cycle->3)
  :log info "$SMP Continuing the update cycle after a reboot: `$bootTaskComment`, installed RouterOS: `v$osVersion`"

  # The startup task fires at uptime 10-35 s. On a hAP, a reboot that early in the first boot of
  # new RouterOS was logged as "rebooted without proper shutdown", so the RouterBOOT step waits.
  # The report waits too: without an RTC the clock is off until /ip cloud or NTP sets it (about
  # a minute in tests), and DNS answered only at uptime 30-38 s. Two minutes covers all three.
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
        # current-firmware changes only after a reboot. Upgrading again is harmless.
        :log info "$SMP Upgrading routerboard firmware from v.$fwCurrent to v.$fwUpgrade"
        :do {
          /system routerboard upgrade
          /system scheduler set $bootTask comment=("bkpupd,1,await-routerboot," . $fromOs . "," . ($cycle->4) . "," . $fwUpgrade)
          :set phase "routerboot"
        } on-error={
          :log error "$SMP Routerboard firmware upgrade failed"
          :set routerbootStatus "upgrade from v$fwCurrent to v$fwUpgrade failed, check device logs"
          :set isRouterbootOk false
        }
      } else={
        :set routerbootStatus "v$fwCurrent, no upgrade needed"
      }
    }
  }
}

:if ($phase = "routerboot") do={
  :log info "$SMP routerboard upgrade process was completed, going to reboot in a moment!"
  /system reboot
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

## IP address detection and anonymous statistics, on normal runs and update reports
:if ($phase != "routerboot" and ($detectPublicIpAddress = true or $anonStats = true)) do={
  :local statsQuery ""
  :if ($anonStats = true) do={
    :local deviceMode "none"
    # device-mode exists on v7 only, and v6 rejects the whole script at parse time if it sees the menu
    :if ($osMajor >= 7) do={
      :local deviceModeFunc [:parse ":return [/system device-mode get mode]"]
      :do { :set deviceMode [$deviceModeFunc] } on-error={}
    }
    :local query ("\?mode=" . $scriptMode . "&scriptver=" . $scriptVersion . "&updatechannel=" . $updateChannel . "&osver=" . $osVersion . "&phase=" . $phase . "&forcebackup=" . $forceBackup . "&onlypatchupdates=" . $installOnlyPatchUpdates . "&model=" . $deviceRbModel . "&deviceboard=" . $deviceBoardName . "&arch=" . [/system resource get architecture-name] . "&rb=" . $isRouterboard . "&content=" . $backupContent . "&devmode=" . $deviceMode . "&majorupgrade=" . $allowMajorUpgrade)
    # /tool fetch rejects a URL with a space, and v7 CHR board names have them
    :for i from=0 to=([:len $query] - 1) do={
      :local char [:pick $query $i]
      :if ($char = " ") do={ :set char "%20" }
      :set statsQuery ($statsQuery . $char)
    }
  }

  :local publicIpAddress [$FuncPublicIp query=$statsQuery withFallback=$detectPublicIpAddress]
  :if ($detectPublicIpAddress = true) do={
    :set mailBodyDeviceInfo ($mailBodyDeviceInfo . "\r\nPublic IP address: $publicIpAddress")
    :log info "$SMP Public IP address detected: `$publicIpAddress`"
  }
}

## REPORT: the last run of an update cycle. Creates the after-update backup and sends the final report.
:if ($phase = "report") do={
  :local fromOs ($cycle->3)
  :local toOs ($cycle->4)
  :local mailSubject $mailSubjectPrefix
  :local mailBody ""
  :local mailAttachments [:toarray ""]

  :if ($isOsUpdated) do={
    :log info "$SMP Successfully verified new RouterOS version: from `v$fromOs` to `v$osVersion`"
    :set mailSubject ($mailSubject . " - Update completed")
    :set mailBody ("RouterOS upgrade process was completed\r\nRouterOS version: v.$fromOs -> v.$osVersion")
    :if ($osVersion != $toOs) do={
      :set mailBody ($mailBody . " (the update check offered v.$toOs, the installer took the release available at install time)")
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

  # The update has already happened, and keeping the attachments for a later run would leave
  # secrets on the device. So retry within this run, then give up.
  :local isMailSent false
  :for attempt from=1 to=3 do={
    :if (!$isMailSent) do={
      :set isMailSent [$FuncSendEmail to=$emailAddress subject=$mailSubject body=$mailBody files=$mailAttachments]
      :if (!$isMailSent and $attempt < 3) do={
        :log warning "$SMP Final report not sent, retrying in a minute (attempt $attempt of 3)"
        :delay 1m
      }
    }
  }

  :foreach fileName in=$mailAttachments do={
    :do { /file remove [find name=$fileName] } on-error={ :log warning "$SMP Could not remove file `$fileName`" }
  }
  :do { /system scheduler remove [find name=$bootTaskName] } on-error={ :log error "$SMP Could not remove the startup task `$bootTaskName`" }

  :if ($isMailSent) do={
    :log info "$SMP Final report email sent successfully, the update cycle is finished."
  } else={
    :log error "$SMP The update cycle is finished, but the final report email could not be sent."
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
    :log info ("$SMP Setting update channel to `$updateChannel`")
    /system package update set channel=$updateChannel
    :log info ("$SMP Checking for new RouterOS version. Current installed version is: `$osVersion`")
    /system package update check-for-updates

    # In lab and hAP tests from a scheduler the check finished before returning, but PR #85 saw
    # it return early in the field. So poll for a final status, with a timeout as the fallback.
    :local packageUpdateStatus "undefined"
    :local checkTimeout 60
    :local checkCounter 0
    :delay 2s
    :while ($checkCounter < $checkTimeout) do={
      :set packageUpdateStatus [/system package update get status]
      :if ($packageUpdateStatus = "New version is available" or $packageUpdateStatus = "System is already up to date") do={
        :set checkCounter $checkTimeout
      } else={
        :delay 1s
        :set checkCounter ($checkCounter + 1)
      }
    }

    :set routerOsVersionAvailable [/system package update get latest-version]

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

    # A channel can offer an older release, for example long-term after stable
    :if ($newNum <= $osNum) do={
      :set skipReason "it is not newer than the installed version"
    }
    :if ($skipReason = "" and $newMajor != $osMajor and $allowMajorUpgrade != true) do={
      :set skipReason "it is a new major version, and `allowMajorUpgrade` is not enabled"
    }
    # v6 channels offered v7 releases older than the script supports (7.12.1 on 6.49.18)
    :if ($skipReason = "" and $newMajor != $osMajor and $newNum < [$FuncVersionNum "7.23"]) do={
      :set skipReason "the script supports v7.23 or newer only"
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

      :set mailSubjectPartAction "Update preparation"
      :set mailPtBodyAction ($mailPtBodyAction . "\r\nThe update process for device '$deviceIdentityName' is scheduled to upgrade RouterOS from version v.$osVersion to version v.$routerOsVersionAvailable (Update channel: $updateChannel)")
      :set mailPtBodyAction ($mailPtBodyAction . "\r\nPlease note: The update will proceed only after a successful backup.")
      :set mailPtBodyAction ($mailPtBodyAction . "\r\nA final report with detailed information will be sent once the update process is completed.")
      :set mailPtBodyAction ($mailPtBodyAction . "\r\nIf you do not receive a second email within the next 10 minutes, there may be an issue. Please check your device logs for further information.")
    }

    :do {
      :set mailAttachments [$FuncCreateBackups baseName=$backupName content=$backupContent password=$backupPassword sensitive=$sensitiveDataInConfig osMajor=$osMajor]
      :set mailPtSubjectBackup "Backup created"
      :set mailPtBodyBackup "System backups have been successfully created and attached to this email."
    } on-error={
      :set isOsNeedsToBeUpdated false
      :set mailPtSubjectBackup "Backup failed"
      :set mailPtBodyBackup "The script failed to create backups. Please check device logs for more details."
      :log warning "$SMP Backup creation failed. Update process will be canceled if automatic update is enabled"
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

    :if ([$FuncSendEmail to=$emailAddress subject=$mailSubject body=$mailBody files=$mailAttachments] != true) do={
      :set isOsNeedsToBeUpdated false
      :log error "$SMP The script will not proceed with the update process, because the email was not sent."
    }
  }

  :if ([:len $mailAttachments] > 0) do={
    :log info "$SMP Cleaning up backup files from the file system..."
    :foreach fileName in=$mailAttachments do={
      :do { /file remove [find name=$fileName] } on-error={ :log warning "$SMP Could not remove file `$fileName`" }
    }
  }

  :if ($isOsNeedsToBeUpdated) do={
    :log info "$SMP everything is ready to install new RouterOS, going to start the update process and reboot the device."
    # The startup task restarts the script after the reboot. Its on-event never changes, the
    # cycle state lives in the comment, and nothing is installed unless that state reads back.
    :local cycleState ("bkpupd,1,await-os," . $osVersion . "," . $routerOsVersionAvailable)
    :do {
      /system scheduler add name=$bootTaskName start-time=startup interval=0 policy=ftp,read,write,policy,test,sensitive,reboot comment=$cycleState on-event=":global bkpupdBoot true; /system script run BackupAndUpdate"
      :if ([/system scheduler get [find name=$bootTaskName] comment] != $cycleState) do={ :error "cycle state not saved" }
      /system package update install
    } on-error={
      :do { /system scheduler remove [find name=$bootTaskName] } on-error={}
      :log error "$SMP Failed to install new RouterOS version. Please check device logs for more details."
      $FuncSendEmail to=$emailAddress subject=($mailSubjectPrefix . " - Update failed") body="The script was unable to install new RouterOS version. Please check device logs for more details." files=""
      :error $exitErrorMessage
    }
  }
}

:log info "$SMP the script has finished, phase: `$phase` \n\n"
