#!/bin/bash
# This file is imported by backup.sh

# Helper functions
function wait_for_enter() {
  if [ ! -v unattended_mode ]; then
    read -p "" </dev/tty
  else
    sleep 8
  fi
}

# Estimate the backup size based on what is backed up
function estimate_backup_size() {
  local backup_size=0

  if [ "$backup_contacts" = "yes" ]; then
    local contacts_count=$(adb shell content query --uri content://contacts/people | wc -l)
    local sms_count=$(adb shell content query --uri content://sms/ | wc -l)
    local call_log_count=$(adb shell content query --uri content://call_log/calls | wc -l)

    # Here we estimate that a contact is 4 KB, an SMS is 1 KB and a call log is 0,5 KB
    local contacts_size=$(echo "$contacts_count * 4" | bc)
    local sms_size=$(echo "$sms_count * 1" | bc)
    local calls_size=$(echo "$call_log_count * 0.5" | bc)
    backup_size=$(echo "$backup_size + $contacts_size + $sms_size + $calls_size" | bc)
  fi

  if [ "$backup_storage" = "yes" ]; then
    # Use du to get the actual used space in KB
    local storage_size=$(adb shell du -sk /storage/emulated/0 | awk '{print $1}')
    backup_size=$(echo "$backup_size + $storage_size" | bc)
  fi

  if [ "$backup_apps" = "yes" ]; then
    local apks_size=$(adb shell 'for p in $(pm list packages -3 -f | sed -E "s/package://; s/=.*//"); do stat -c%s "$p" 2>/dev/null; done' | awk '{s+=$1} END {print int(s/1024)}')
    backup_size=$(echo "$backup_size + $apks_size" | bc)
  fi

  backup_size=$(echo "$backup_size" | awk '{print int($1)}')
  echo "$backup_size"
}

# Checks if the user has enough free space to backup the device in the current directory
# Usage: enough_free_space <directory> <estimated_size_var>
# Returns 0 (enough space) or 1 (not enough space)
# Stores the estimated size in the variable named by the second parameter
function enough_free_space() {
  local directory="$1"
  local -n estimated_size_ref="$2" # Use nameref for indirect assignment

  local backup_size=$(estimate_backup_size)
  estimated_size_ref=$backup_size
  local required_size=$backup_size

  # The script first gathers all data to ./.tmp, compresses it into an archive and finally deletes the temporary directory.
  # Therefore, we need to bear both cases in mind.

  # Get mount points to check if directories are on the same drive
  # We're using df because the macOS version of stat doesn't support -c
  # The sed command keeps everything after the "Capacity" column, as mount points may contain spaces
  local current_dir_mount=$(df -P . | tail -n 1 | sed 's/^.*[0-9]% *//')
  local target_dir_mount=$(df -P "$directory" | tail -n 1 | sed 's/^.*[0-9]% *//')

  # Double required space if that's the case
  if [ "$current_dir_mount" = "$target_dir_mount" ]; then
    required_size=$((backup_size * 2))
  fi

  # Check free space in both the target directory and current working directory
  local target_free_space=$(df -k "$directory" | tail -n 1 | awk '{print $4}')
  local current_free_space=$(df -k . | tail -n 1 | awk '{print $4}')

  # Check if either directory has insufficient space
  if [ "$target_free_space" -lt "$required_size" ] || [ "$current_free_space" -lt "$required_size" ]; then
    return 1
  fi

  return 0
}

# "cecho" makes output messages yellow, if possible
function cecho() {
  local msg="$1" bg_response

  # Check the terminal background color only once per script run
  if [[ ! -v _TERM_BG_LIGHT ]]; then
    # Assume a dark background
    _TERM_BG_LIGHT=0

    # Query terminal using the OSC 11 escape sequence
    if stty -g &>/dev/null; then
      local old_stty=$(stty -g)
      stty -echo -icanon min 0 time 5 2>/dev/null
      printf '\e]11;?\a' > /dev/tty
      bg_response=$(dd bs=30 count=1 2>/dev/null < /dev/tty)
      stty "$old_stty"
    fi

    # Parse the reply.
    # Expected format: rgb:RRRR/GGGG/BBBB
    if [[ $bg_response =~ rgb:([0-9a-fA-F]{1,4})/([0-9a-fA-F]{1,4})/([0-9a-fA-F]{1,4}) ]]; then
      # Convert from 16-bit to 8-bit
      local r=$(( 16#${BASH_REMATCH[1]} >> 8 ))
      local g=$(( 16#${BASH_REMATCH[2]} >> 8 ))
      local b=$(( 16#${BASH_REMATCH[3]} >> 8 ))
      # sRGB luminance, scaled
      local lum=$(( (2126 * r + 7152 * g + 722 * b) / 10000 ))
      (( lum > 128 )) && _TERM_BG_LIGHT=1
    fi
  fi

  # Fall back to standard printf (without setting any colors) if we couldn't get the terminal background color.
  # Checking $lum instead of $bg_response because the former is set only if $bg_response passes the validation regex.
  # Better safe than sorry.
  if [ -n "$lum" ]; then
    if (( _TERM_BG_LIGHT )); then
      # Bold black
      tput setaf 0
      tput bold
    else
      # Bright yellow
      tput setaf 11
    fi
    printf '%s' "$msg"
    tput sgr0
  else
    printf '%s' "$msg"
  fi
  printf '\n'
}

function check_adb_connection() {
  adb kill-server &> /dev/null || true
  cecho "Please enable developer options and USB debugging on your device, connect it to your computer and set it to file transfer mode. Then, press Enter to continue."
  cecho "Samsung users may need to temporarily disable 'Auto Blocker' first."
  wait_for_enter
  adb devices > /dev/null
  cecho "If you have connected your device correctly, you should now see a message asking for access to your phone. Allow it, then press Enter to go to the last step."
  cecho "Tip: If this is not the first time you're using this script, you might not need to allow anything."
  wait_for_enter
  adb devices
  cecho "Can you see your device in the list above, and does it say 'device' next to it? If not, quit this script (ctrl+c) and try again."
  cecho "If you can see your device, press Enter to continue."
  wait_for_enter
}

function uninstall_companion_app() {
  # Don't run this function in GitHub Actions or another CI
  if [ ! -v CI ]; then
    cecho "Attempting to uninstall companion app."
    adb uninstall com.example.companion_app &> /dev/null || true # Legacy companion app
    adb uninstall mrrfv.backup.companion &> /dev/null || true
  fi
}

function install_companion_app() {
  # Don't run this function in GitHub Actions or another CI
  if [ ! -v CI ]; then
    cecho "Open Android Backup will install a companion app on your device, which will allow for contacts and other data to be backed up and restored."
    cecho "The companion app is open-source, and you can see what it's doing under the hood on GitHub."
    if [ ! -f open-android-backup-companion.apk ]; then
      cecho "Downloading companion app."
      # -L makes curl follow redirects, -f returns an exit code different than 0 when the request fails
      if curl -L -f -o open-android-backup-companion.apk "https://github.com/mrrfv/open-android-backup/releases/download/$APP_VERSION/app-release.apk" ; then
        echo "Stable version downloaded successfully"
      else
        # A fallback to the unstable build prevents a 'race condition' where the user executes the latest version of the script while
        # GitHub hasn't finished building the companion app yet.
        cecho "Couldn't download stable version! Trying an unstable build."
        curl -L -f -o open-android-backup-companion.apk "https://mrrfv.github.io/open-android-backup/preview/app-release.apk"
      fi
    else
      cecho "Companion app already downloaded."
    fi
    uninstall_companion_app
    cecho "Installing companion app."
    cecho "IMPORTANT: If this appears to be stuck, check your device for any Play Protect warnings and press 'More details' -> 'Install anyway' to continue. The app is falsely flagged by Google."
    adb install -r open-android-backup-companion.apk
    cecho "Granting required permissions to companion app."
    permissions=(
    'android.permission.READ_CONTACTS'
    'android.permission.WRITE_CONTACTS'
    'android.permission.READ_EXTERNAL_STORAGE'
    'android.permission.READ_SMS'
    )
    # Grant permissions
    for permission in "${permissions[@]}"; do
      adb shell pm grant mrrfv.backup.companion "$permission" || cecho "Couldn't assign permission $permission to the companion app - this is not a fatal error, and you will just have to allow this permission in the app." 1>&2
    done
  fi
}

# A function that takes a prompt, an array of options, and a result variable as arguments
# and uses whiptail to display a menu for selecting an option
# The selected option is stored in the result variable
# If no option is selected or an error occurs, the function exits with an error message
function select_option_from_list() {
  # Assign the arguments to local variables
  local prompt="$1"
  local options=("${!2}") # Use indirect expansion to get the array from the second argument
  local result_var="$3"

  # Check if the options array is empty
  if [[ ${#options[@]} -eq 0 ]]; then
    echo "No options provided. Exiting."
    exit 1
  fi

  # Build an array of whiptail options from the options array
  local whiptail_options=()
  for ((i=0; i<${#options[@]}; i++)); do
    whiptail_options+=("$i" "${options[$i]}")
  done

  # Use whiptail to display a menu and get the selected index
  local selected_index=$(whiptail --title "Select an option" --menu "$prompt" $LINES $COLUMNS $(( $LINES - 8 )) "${whiptail_options[@]}" 3>&1 1>&2 2>&3)

  # Check if whiptail exited with a non-zero status or if no option was selected
  if [[ $? -ne 0 || -z "$selected_index" ]]; then
    echo "No option selected or whiptail error. Exiting."
    exit 1
  fi

  # Get the selected option from the options array using the selected index
  local selected_option="${options[$selected_index]}"

  # Use indirect assignment to store the selected option in the result variable
  eval $result_var="'$selected_option'"
}


function get_text_input() {
  local prompt="$1"
  local result_var="$2"
  local default_text="$3"

  while true; do
    local text_input=$(whiptail --title "$prompt" --inputbox "" $LINES $COLUMNS "$default_text" 3>&1 1>&2 2>&3)

    if [[ $? -ne 0 ]]; then
      echo "No text entered or whiptail error. Exiting."
      exit 1
    fi

    if [[ -z "$text_input" ]]; then
      whiptail --title "Error" --msgbox "Text cannot be empty. Please enter some text." $LINES $COLUMNS
      echo "Sleeping for 3 seconds to allow you to exit if needed..."
      sleep 3
    else
      printf -v "$result_var" '%s' "$text_input"
      break
    fi
  done
}

# Cleans up a path dragged into the terminal
# Usage: clean_path <path>
function clean_path() {
  local path="${1%"${1##*[![:space:]]}"}" # Trim trailing whitespace

  # Backslashes are valid in file names, so only remove them if the path doesn't exist as written
  if [ ! -e "$path" ]; then
    path=$(printf '%s' "$path" | sed 's/\\\(.\)/\1/g')
  fi

  printf '%s\n' "$path"
}

function remove_backup_tmp() {
  local cleaned=false

  # Check BACKUP_TMP_DIR variable (backup/restore scripts set this)
  if [ -n "$BACKUP_TMP_DIR" ] && [ -e "$BACKUP_TMP_DIR" ]; then
    cecho "Cleaning up target dir: $BACKUP_TMP_DIR"
    if [ "$data_erase_choice" = "Slow" ]; then
      srm -v -r -l "$BACKUP_TMP_DIR"
    elif [ "$data_erase_choice" = "Extra Slow" ]; then
      srm -v -r "$BACKUP_TMP_DIR"
    else
      rm -rf "$BACKUP_TMP_DIR"
    fi
    cleaned=true
  fi

  if [ "$cleaned" = false ]; then
    cecho "No temporary files found."
  else
    cecho "Cleanup complete."
  fi
}

function retry() {
    local -r -i max_attempts="$1"; shift
    local -i attempt_num=1
    until "$@"
    do
        if ((attempt_num==max_attempts))
        then
            echo "Attempt $attempt_num failed and there are no more attempts left!"
            return 1
        else
            echo "Attempt $attempt_num failed! Trying again in $attempt_num seconds..."
            sleep $((attempt_num++))
        fi
    done
}

# Usage: get_file <directory> <file> <destination>
function get_file() {
  if [ "$export_method" = 'tar' ]; then
    (adb exec-out "tar -c -C $1 $2 2> /dev/null" | pv -p --timer --rate --bytes | tar -C "$3" -xf -) || cecho "Errors occurred while backing up $2 - this file (or multiple files) might've been ignored." 1>&2
  else # we're falling back to adb pull if the variable is empty/unset
    adb pull "$1"/"$2" "$3" || cecho "Errors occurred while backing up $2 - this file (or multiple files) might've been ignored." 1>&2
  fi
}

# Usage: send_file <directory> <file> <destination>
function send_file() {
  if [ "$export_method" = 'tar' ]; then
    # COPYFILE_DISABLE and --no-xattrs stop macOS tar from adding its metadata (including "._" files) to the archive
    local tar_options=()
    if [ "$(uname)" = "Darwin" ]; then
      tar_options+=(--no-xattrs)
    fi
    (COPYFILE_DISABLE=1 tar -c "${tar_options[@]}" -C "$1" "$2" 2> /dev/null | pv -p --timer --rate --bytes | adb exec-in tar -C "$3" -xf -) || cecho "Errors occurred while restoring $2 - this file (or multiple files) might've been ignored." 1>&2
  else # we're falling back to adb push if the variable is empty/unset
    adb push "$1"/"$2" "$3" || cecho "Errors occurred while restoring $2 - this file (or multiple files) might've been ignored." 1>&2
  fi
}

# Usage: directory_ok <directory>
# Returns 0 (true) or 1 (false)
function directory_ok() {
    if [ ! -d "$1" ]; then
      cecho "Can't find directory '$1'"
      echo "Please re-enter the path, or hit ^C to exit"
      return 1
    fi
    if [ ! -w "$1" ]; then
      cecho "No write permission for directory '$1'"
      echo "Please enter  a new path, or hit ^C to exit"
      return 1
    fi
    return 0
}

# Warns about files on the device that would overwrite each other in a case-insensitive backup location (the default on macOS)
# Usage: warn_about_case_clashes <backup_directory>
function warn_about_case_clashes() {
  local testfile="$1/.oab-case-test" case_insensitive="no"

  # Create a file and check whether it can also be found using an uppercase name
  touch "$testfile"
  if [ -e "$1/.OAB-CASE-TEST" ]; then
    case_insensitive="yes"
  fi
  rm -f "$testfile"

  if [ "$case_insensitive" = "no" ]; then
    return 0
  fi

  cecho "Case insensitive file system detected. Checking for filenames that differ only in case..."
  # Print every path that's identical to another one after converting both to lowercase
  # We're lowercasing in Bash, as some versions of awk (e.g. the default one on Debian) only lowercase English letters
  local -A first_seen printed
  local path key clashes=()
  while IFS= read -r path; do
    key="${path,,}"
    if [ -z "${first_seen[$key]}" ]; then
      first_seen[$key]="$path"
      continue
    fi
    if [ -z "${printed[$key]}" ]; then
      clashes+=("${first_seen[$key]}")
      printed[$key]=1
    fi
    clashes+=("$path")
  done < <(adb shell 'find /storage/emulated/0 2>/dev/null' | tr -d '\r')

  if [ ${#clashes[@]} -gt 0 ]; then
    cecho "WARNING: the backup location doesn't distinguish between uppercase and lowercase letters, and you have clashing file names on your device:"
    printf '%s\n' "${clashes[@]}"
    cecho "Only one of each will be backed up. To keep them all, stop now and rename them on your device, or choose a different location."
    cecho "Press Enter to continue anyway, or Ctrl+C to stop."
    wait_for_enter
  fi
}

# Prompts the user to enter and confirm a password
# Usage: get_password_input <prompt_message> <result_variable>
function get_password_input() {
  local prompt_message="$1"
  local -n password_ref="$2"  # Use nameref for indirect assignment

  while true; do
    cecho "$prompt_message"
    IFS= read -s password_input
    echo
    cecho "Re-enter the password to confirm:"
    IFS= read -s password_confirm
    echo
    if [ "$password_input" = "$password_confirm" ]; then
      password_ref="$password_input"
      unset password_confirm
      break
    else
      cecho "Passwords do not match. Please try again."
    fi
  done
}
