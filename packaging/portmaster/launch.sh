#!/bin/bash
# Starts sorz, the port of Streets of Rage (Mega Drive, 1991), from PortMaster. The player's own
# ROM of the cartridge goes in sorz/gamedata.

# PortMaster's folder, found as every port finds it.
XDG_DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}

if [ -d "/opt/system/Tools/PortMaster/" ]; then
  controlfolder="/opt/system/Tools/PortMaster"
elif [ -d "/opt/tools/PortMaster/" ]; then
  controlfolder="/opt/tools/PortMaster"
elif [ -d "$XDG_DATA_HOME/PortMaster/" ]; then
  controlfolder="$XDG_DATA_HOME/PortMaster"
else
  controlfolder="/roms/ports/PortMaster"
fi

source "$controlfolder/control.txt"
[ -f "$controlfolder/mod_$CFW_NAME.txt" ] && source "$controlfolder/mod_$CFW_NAME.txt"
get_controls

GAMEDIR="/$directory/ports/sorz"
cd "$GAMEDIR" || exit 1
> "$GAMEDIR/log.txt" && exec > >(tee "$GAMEDIR/log.txt") 2>&1

# PortMaster's message on screen where it has one (older versions have none).
say() {
  if type pm_message > /dev/null 2>&1; then
    pm_message "$1"
  else
    echo "$1"
  fi
}

# The ROM: the first file in gamedata other than its README. sorz checks that it is the 1991
# cartridge's and says so in log.txt when it is not.
rom=""
for file in gamedata/*; do
  case "$(basename "$file")" in
    README.txt) ;;
    *) [ -f "$file" ] && rom="$GAMEDIR/$file" && break ;;
  esac
done
if [ -z "$rom" ]; then
  say "Copy your ROM of Streets of Rage (the 1991 cartridge) into ports/sorz/gamedata."
  sleep 5
  exit 1
fi

# The game keeps its settings and its replays in sorz/conf/sorz, with the port. They are given to
# it by its options and not by XDG_CONFIG_HOME, which the sound server's client would read too.
mkdir -p "$GAMEDIR/conf/sorz/saves"

# Undoes what follows when the script ends, however it ends.
gptokeyb_pid=""
gbm_dir=""
governors=()
cleanup() {
  for saved in "${governors[@]}"; do
    echo "${saved#*=}" > "${saved%%=*}/scaling_governor"
  done
  # Where PortMaster starts gptokeyb through sudo, the PID is sudo's, and sudo passes on no signal
  # from this script: gptokeyb, its child, is stopped by its own PID.
  if [ -n "$gptokeyb_pid" ]; then
    $ESUDO kill $(pgrep -P "$gptokeyb_pid" 2> /dev/null) "$gptokeyb_pid" 2> /dev/null
  fi
  [ -n "$gbm_dir" ] && rm -r "$gbm_dir"
}
trap cleanup EXIT

# The processor at its full speed while the game runs, each policy's governor put back after.
# Under the game's light load a governor that follows the load (the RG ARC's) keeps the clock low,
# and the frames that cost more then miss the display's.
for policy in /sys/devices/system/cpu/cpufreq/policy*; do
  [ -w "$policy/scaling_governor" ] || continue
  grep -qw performance "$policy/scaling_available_governors" 2> /dev/null || continue
  governors+=("$policy=$(cat "$policy/scaling_governor")")
  echo performance > "$policy/scaling_governor"
done

# SDL loads libgbm.so.1, which some systems name only libgbm.so. The port's folder may be on a FAT
# card, which holds no links, so the name that SDL expects links to it from a folder in the
# system's temporary area.
lib_dirs="/usr/lib /usr/lib64 /usr/lib/$(uname -m)-linux-gnu /lib /lib64 /lib/$(uname -m)-linux-gnu"
find_lib() {
  for dir in $lib_dirs; do
    [ -e "$dir/$1" ] && echo "$dir/$1" && return 0
  done
  return 1
}
if ! find_lib libgbm.so.1 > /dev/null && gbm=$(find_lib libgbm.so); then
  gbm_dir=$(mktemp -d)
  ln -s "$gbm" "$gbm_dir/libgbm.so.1"
  export LD_LIBRARY_PATH="$gbm_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

# The controller's mapping from PortMaster, and its exit: Select and Start together end the game.
export SDL_GAMECONTROLLERCONFIG="$sdl_controllerconfig"
$GPTOKEYB "sorz" &
gptokeyb_pid=$!

# PortMaster's own steps around a game, in the versions that have them. The script ends with the
# game's status.
if type pm_platform_helper > /dev/null 2>&1; then
  pm_platform_helper "$GAMEDIR/sorz"
fi
./sorz --fullscreen --config "$GAMEDIR/conf/sorz" --saves "$GAMEDIR/conf/sorz/saves" "$rom"
status=$?
if type pm_finish > /dev/null 2>&1; then
  pm_finish
fi
exit $status
