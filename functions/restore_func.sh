#!/bin/bash
# This file is imported by backup.sh

function restore_func() {
  while true; do
  if [ ! -v archive_path ]; then
    # Ask the user for the backup location
    # If zenity is available, we'll use it to show a graphical file chooser
    # TODO: Extract this into a function since similar code is used when backing up
    if command -v zenity >/dev/null 2>&1; then
      cecho "A graphical file chooser dialog will be open."
      cecho "You will be prompted for the location of the backup archive to restore. Press Enter to continue."
      wait_for_enter

      # Dynamically set the default directory based on the operating system
      zenity_backup_default_dir="$HOME"
      if [ "$(uname -r | sed -n 's/.*\( *Microsoft *\).*/\1/ip')" ]; then
        zenity_backup_default_dir="/mnt/c/Users"
      fi

      archive_path=$(zenity --file-selection --title="Choose the backup location" --filename="$zenity_backup_default_dir" 2>/dev/null | tail -n 1 | sed 's/\r$//;s/[[:space:]]*$//' || true)
      cecho "DEBUG: Zenity returned: '$archive_path'"
    else
      cecho "DEBUG: No Zenity, using CLI"
      get_text_input "Please provide the location of the backup archive to restore (drag-n-drop, remove quotation marks):" archive_path ""
      archive_path=$(clean_path "$archive_path")
      cecho "Install zenity to use a graphical file chooser."
    fi
  else
    # Trim existing archive_path variable too
    archive_path=$(echo "$archive_path" | sed 's/\r$//;s/[[:space:]]*$//')
  fi

  if [ ! -f "$archive_path" ]; then
    cecho "The specified backup location doesn't exist or isn't a file."
    unset archive_path
    continue
  fi
  
  break
  done

  # Use clean temp name to avoid 7z path conflict
  BACKUP_TMP_DIR="${archive_path%.*}.tmp"
  cecho "Extracting archive to $BACKUP_TMP_DIR"

  # Clean previous failed extractions
  rm -rf "$BACKUP_TMP_DIR"
  mkdir -p "$BACKUP_TMP_DIR" # Create the directory for the free space check

  # Ensure there's enough space to extract the archive on the device
  # Note: this is a very rough estimate as we're not taking the compression ratio into account
  # This doesn't work on macOS so we'll skip it there
  if [[ "$(uname)" != "Darwin" ]]; then
    archive_size_kb=$(stat --printf="%s" "$archive_path" | awk '{print $1/1024}')
    # Note: the lack of $ in archive_size_kb is intentional. The function expects the variable name.
    if ! enough_free_space "$BACKUP_TMP_DIR" "archive_size_kb"; then
      cecho "Less than $archive_size_kb KB of free space available in $BACKUP_TMP_DIR - not enough to extract this backup."
      cecho "Please free up some space and try again."
      exit 1
    fi
  fi

  # The password is already set if the user is using unattended mode
  if [ -z "$archive_password" ]; then
    get_password_input "Enter the password to decrypt the backup archive (input will be hidden):" archive_password
  fi
  7z x "$archive_path" "-o$BACKUP_TMP_DIR" < <(echo "$archive_password")
  unset archive_password

  # Check if directories are empty
  apps_empty=$(find "$BACKUP_TMP_DIR/Apps" -mindepth 1 | read -r && echo "no" || echo "yes")
  storage_empty=$(find "$BACKUP_TMP_DIR/Storage" -mindepth 1 | read -r && echo "no" || echo "yes")
  contacts_empty=$(find "$BACKUP_TMP_DIR/Contacts" -mindepth 1 | read -r && echo "no" || echo "yes")

  # Prepare whiptail options based on directory content
  whiptail_options=()
  if [ "$apps_empty" = "no" ]; then
    whiptail_options+=("Applications" "Installed apps" ON)
  fi
  if [ "$storage_empty" = "no" ]; then
    whiptail_options+=("Storage" "Photos, downloads, other files" ON)
  fi
  if [ "$contacts_empty" = "no" ]; then
    whiptail_options+=("Contacts" "People & address book" ON)
  fi

  # Ask the user what data to restore
  if [ ${#whiptail_options[@]} -eq 0 ]; then
    # TODO: DRY - safely jump to the ending cleanup section of the script instead
    uninstall_companion_app
    remove_backup_tmp
    cecho "No data to restore - this archive appears to be empty. Try opening it with 7-Zip - if there is valid data inside, please file a bug report."
    exit 0
  fi
  # Skip the menu if what to restore has already been set using environment variables
  if [ ! -v restore_apps ] && [ ! -v restore_storage ] && [ ! -v restore_contacts ]; then
    selected_items=$(whiptail --title "Restore data" --checklist "Select the categories of data to restore." 20 60 3 "${whiptail_options[@]}" 3>&1 1>&2 2>&3)

    # whiptail quotes the selected items, but dialog (used on macOS) doesn't, so we remove the quotes
    for item in ${selected_items//\"/}; do
      case $item in
        "Applications")
          restore_apps="yes"
          ;;
        "Storage")
          restore_storage="yes"
          ;;
        "Contacts")
          restore_contacts="yes"
          ;;
      esac
    done
  else
    # Pre-select all items (same behavior as the menu)
    [ "$apps_empty" = "yes" ] || : "${restore_apps=yes}"
    [ "$storage_empty" = "yes" ] || : "${restore_storage=yes}"
    [ "$contacts_empty" = "yes" ] || : "${restore_contacts=yes}"
  fi

  if [ "$restore_apps" = "yes" ]; then
    # Restore applications
    cecho "Restoring applications."
    # We don't want a single app to break the whole script
    set +e
    # Apps containing their own directories may contain split APKs, which need to be installed using adb install-multiple.
    # Those without directories were created by past versions of this script and need to be imported the traditional way.

    # Determine OS and set a command to install apks
    if [[ "$(uname -r | sed -n 's/.*\( *Microsoft *\).*/\1/ip')" ]]; then
      cecho "Windows/WSL detected"
      install_cmd="timeout 900 ./windows-dependencies/adb/adb.exe install-multiple"
    elif [[ "$(uname)" == "Darwin" ]]; then
      cecho "macOS detected"
      install_cmd="gtimeout 900 adb install-multiple"
    else
      cecho "Linux detected"
      install_cmd="timeout 900 adb install-multiple"
    fi
    # Handle split APKs
    # Find directories in the Apps directory
    # mapfile and arrays are used so that paths containing spaces aren't split apart
    mapfile -t apk_dirs < <(find "$BACKUP_TMP_DIR/Apps" -mindepth 1 -maxdepth 1 -type d)
    for apk_dir in "${apk_dirs[@]}"; do
      # Install all APKs in the directory
      # the APK files are sorted to ensure that base.apk is installed before split APKs
      mapfile -t apk_files < <(find "$apk_dir" -type f -name "*.apk" | sort)
      $install_cmd "${apk_files[@]}"
    done

    # Now all that's left is ensuring backwards compatibility with old backups
    # Look for APK files in the Apps directory
    mapfile -t apk_files < <(find "$BACKUP_TMP_DIR/Apps" -maxdepth 1 -type f -name "*.apk" | sort)
    # Notify if an old backup is being restored
    if [ ${#apk_files[@]} -gt 0 ]; then
      cecho "Old backup with no split APKs detected."
    fi
    # Install all APKs
    if [[ "$(uname -r | sed -n 's/.*\( *Microsoft *\).*/\1/ip')" ]]; then
      cecho "Windows/WSL detected"
      for apk_file in "${apk_files[@]}"; do
        timeout 900 ./windows-dependencies/adb/adb.exe install "$apk_file"
      done
    else
      cecho "macOS/Linux detected"
      if [[ "$(uname)" == "Darwin" ]]; then
        timeout_cmd="gtimeout"
      else
        timeout_cmd="timeout"
      fi

      for apk_file in "${apk_files[@]}"; do
        $timeout_cmd 900 adb install "$apk_file"
      done
    fi
    set -e
  fi

  if [ "$restore_storage" = "yes" ]; then
    # Restore internal storage
    cecho "Restoring internal storage."
    send_file "$BACKUP_TMP_DIR/Storage" . /storage/emulated/0/
  fi

  if [ "$restore_contacts" = "yes" ]; then
    # Restore contacts
    cecho "Pushing backed up contacts to device."
    # mkdir -p /storage/emulated/0/open-android-backup-temp
    # get_file "$BACKUP_TMP_DIR/Contacts" . /storage/emulated/0/open-android-backup-temp/
    adb push "$BACKUP_TMP_DIR/Contacts" /storage/emulated/0/Contacts_Backup

    adb shell am start -n mrrfv.backup.companion/.MainActivity
    cecho "The companion app has been opened on your device. Please press the 'Auto-restore contacts' button - this will import your contacts to the device's contact database. Press Enter to continue."
    wait_for_enter
  fi

  # Run the third-party restore hook, if enabled.
  if [ "$use_hooks" = "yes" ] && [ "$(type -t restore_hook)" == "function" ]; then
    cecho "Running restore hook in 5 seconds."
    sleep 5
    restore_hook
  elif [ "$use_hooks" = "yes" ] && [ ! "$(type -t restore_hook)" == "function" ]; then
    cecho "WARNING: Hooks are enabled, but the restore hook hasn't been found in hooks.sh."
    cecho "Skipping in 5 seconds."
    sleep 5
  fi

  cecho "Cleaning up..."
  if [ "$restore_contacts" = "yes" ]; then
    adb shell rm -rf /storage/emulated/0/open-android-backup-temp
  fi
  uninstall_companion_app
  remove_backup_tmp

  cecho "Data restored!"
  rm -rf "$BACKUP_TMP_DIR"
}
