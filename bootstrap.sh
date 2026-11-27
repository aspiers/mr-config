#!/bin/bash
#
# Bootstrap a new ~adam using mr.
#
# This essentially does the following steps:
#   - configures ssh
#   - configures git
#   - checks out and installs my hacked version of mr
#   - runs mr bootstrap on a remote copy of home-mrconfig
#   - uses mr to install GNU Stow
#   - uses mr to check out and fixup all repositories
#
# It is designed to be idempotent so can be re-run on failure.

set -e

git_host=git.adamspiers.org
git_local_hostname=coral
git_user=adam
git_user_at_host=$git_user@$git_host
# The following git clone strings require appropriate
# insteadOf to be set up.
# On a vanilla bootstrap, we may not have an ssh key with
# access to this URL:
#mr_upstream_repo="github:kitenet-mr.git"
# so instead get it from my server:
mr_upstream_repo="adamspiers.org:mr.git"
# N.B. this uses the URL rewrite set below

div () {
    echo
    echo "############################################################"
    echo
}

warn () {
    echo "$*" >&2
}

fatal () {
    warn "$*"
    exit 1
}

mr_update_stow_fixups () {
    cd
    for pkg in "$@"; do
        echo "Retrieving $pkg ..."
        # N.B. -i is omitted the first time, since the fixups are expected
        # to fail due to it not having been stowed yet.
        echo "(Any fixups are likely to fail since not yet stowed)"
        if ! mr -r "$pkg" up; then
            echo "It's probably safe to ignore fixup failures above; about to stow and retry fixups ..."
        fi
        # fixups should now work after stowing
        if [ -n "$keep_going" ]; then
            mr -i -r "$pkg" stow && mr -i -r "$pkg" fix ||
                failed="$failed $pkg"
        else
            mr -i -r "$pkg" stow
            mr -i -r "$pkg" fix
        fi
        echo
    done
}

# For private repos, which are defined only in mr.sec.  Only secure
# machines check mr.sec out, and mr aborts on a repo name it doesn't
# know, which would stop the whole bootstrap under set -e.
mr_update_stow_fixups_sec () {
    if [ -e ~/.config/mr.sec/.mrconfig ]; then
        mr_update_stow_fixups "$@"
    else
        echo "Skipping $* since they are defined in mr.sec, which this machine lacks"
    fi
}

# There's a whole bunch more we could check for here, but we don't
# because we want it to work for bare bones installs.
for prog in curl git make zsh; do
    if ! which "$prog" >/dev/null 2>&1; then
        fatal "mr can't bootstrap without $prog"
    fi
done

for prog in ruby virtualenv; do
    if ! which "$prog" >/dev/null 2>&1; then
        warn "Some mr repos need $prog"
    fi
done

# Platform differences in which repos apply are handled by skip
# conditions in groups.d (see on_darwin etc. in sh.d/skippers); only
# what's needed before mr can run belongs here.
if [ "`uname -s`" = Darwin ]; then
    # mr stanzas and fixups assume GNU userland, so put Homebrew's GNU
    # tools first on $PATH for this run.  That includes a current GNU
    # make: macOS's is 3.81, which e.g. treats # inside $(shell ...) as
    # a comment.
    which brew >/dev/null 2>&1 || fatal "mr can't bootstrap on macOS without Homebrew"
    gnu_formulae="coreutils findutils gawk gnu-sed grep make"
    # Not put first on $PATH: fzf isn't GNU, but .zshrc and
    # desktop-config's scripts use it; gcc has no gnubin, only
    # versioned names such as gcc-16.
    other_formulae="fzf gcc"
    for formula in $gnu_formulae $other_formulae; do
        if ! brew list --formula "$formula" >/dev/null 2>&1; then
            echo "Installing $formula via Homebrew ..."
            brew install "$formula"
        fi
    done
    brew_prefix=`brew --prefix`
    for formula in $gnu_formulae; do
        PATH="$brew_prefix/opt/$formula/libexec/gnubin:$PATH"
    done
    export PATH
    echo "Put GNU tools first on \$PATH"
fi

# mr runs stanzas via /bin/sh, so bash-isms like `source` fail when it's
# dash or similar.  Probe the capability rather than the shell's name.
if ! /bin/sh -c 'source /dev/null' >/dev/null 2>&1; then
    warn "/bin/sh ($(readlink -f /bin/sh)) lacks 'source'; mr stanzas must use '.' instead"
fi

# Match the exact name: on case-insensitive filesystems (the macOS
# default) ~/.stow and ~/.STOW are the same directory.
if ls -a ~ | grep -qx '\.stow'; then
    fatal "Rogue ~/.stow - delete it first."
fi

cd

[ -e ~/.zdotuser           ] || ${EDITOR:-vi} ~/.zdotuser
[ -e ~/.localhost-nickname ] || ${EDITOR:-vi} ~/.localhost-nickname
if ! [ -e ~/.localhost-props ]; then
    cat <<EOF > ~/.localhost-props
# List of properties for this machine, which governs how mr manages
# the repositories on it, and how other custom scripts treat the machine.
#
# See ~/org/notes/localhost-props.org for documentation.

moosehall

#main-console
#laptop
routine
#openvpn-server
#SUSE
music
#astronomy
secure
EOF
    ${EDITOR:-vi} ~/.localhost-props
fi

echo "Setting ZDOTDIR to $HOME"
export ZDOTDIR=$HOME

if [ -z "$PERL5LIB" ]; then
    export PERL5LIB=$HOME/lib/perl5
else
    export PERL5LIB=$HOME/lib/perl5:$PERL5LIB
fi
echo "exported PERL5LIB=$PERL5LIB"

# git-annex's ssh caching forces its own socket (-S .git/annex/ssh/...),
# bypassing the ssh master below, which is all a keyless host can use.
# Setting it via the environment keeps it scoped to this run.
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=annex.sshcaching
export GIT_CONFIG_VALUE_0=false
echo "disabled git-annex ssh caching for this run"

[ -d ~/.ssh ] || mkdir ~/.ssh
chmod 700 ~/.ssh

ssh_bootstrap_conf=$HOME/.ssh/config.d/00-BOOTSTRAP
if ! [ -f "$ssh_bootstrap_conf" ]; then
    echo "$ssh_bootstrap_conf does not exist."
    mkdir -p ~/.ssh/config.d
    cat <<EOF > $ssh_bootstrap_conf
Host $git_host
   ControlMaster auto

Host *
   ControlPath ~/.ssh/master-%r@%h:%p
EOF

    # Spoof a rebuild_config line so that rebuild_config will feel safe
    # replacing it.
    ( cat <<EOF; cat $ssh_bootstrap_conf ) > ~/.ssh/config
# Autogenerated from $0 via rebuild_config

EOF

    chmod 600 ~/.ssh/config
    echo "Wrote ~/.ssh/config:"
    echo "--------- 8< --------- 8< --------- 8< --------- 8< ---------"
    cat ~/.ssh/config
    echo "--------- 8< --------- 8< --------- 8< --------- 8< ---------"
    echo
fi

ssh_socket=$HOME/.ssh/master-${git_user_at_host}:22
if [ -S $ssh_socket ]; then
    echo "$ssh_socket already exists"
else
    echo "Executing ssh -NMf $git_user_at_host"
    ssh -NMf $git_user_at_host
    echo
fi

echo -n "Checking passwordless ssh works ... "
cmd="ssh -n -o PasswordAuthentication=no $git_user_at_host hostname 2>&1"
out="`$cmd`"
if [ "$out" != "$git_local_hostname" ]; then
    echo
    fatal "$cmd returned [$out] not $git_local_hostname; aborting."
else
    echo "yep - good!"
fi

div ############################################################

echo "Configuring git ..."
which git >&/dev/null || fatal "git not found on \$PATH; aborting."
git config --global url.ssh://$git_user_at_host/home/$git_user/.srv/git/.insteadof adamspiers.org:

div ############################################################

echo "Setting up ~/bin ..."
# Various .cfg-post.d rely on ~/bin being there.
#
# It must be a real directory: if a package such as desktop-config was
# stowed before bootstrapping, ~/bin may be a folded symlink into that
# package, and then everything linked into ~/bin below would land
# inside its repository, and later stop stow from unfolding ~/bin.
if [ -L ~/bin ]; then
    fatal "~/bin is a symlink (to `readlink ~/bin`), probably folded by stow.
Make it a real directory first, e.g. for desktop-config:

  rm ~/bin && mkdir ~/bin && stow -d ~/.STOW -t ~ desktop-config

removing anything bootstrap.sh previously linked into that package's bin/."
fi
if ! [ -d ~/bin ]; then
    mkdir ~/bin
fi
export PATH=$HOME/bin:$PATH

div ############################################################

third_party_git=$HOME/.GIT/3rd-party

mkdir -p $third_party_git
if [ -d $third_party_git/mr ]; then
    echo "Updating existing mr git repo ..."
    ( cd $third_party_git/mr && git pull -r )
else
    echo "Retrieving upstream git repo for mr: $mr_upstream_repo ..."
    git clone $mr_upstream_repo $third_party_git/mr
    ( cd $third_party_git/mr && git checkout master )
fi
ln -sf $third_party_git/mr/mr ~/bin

if ! [ -e ~/.mrtrust ]; then
    cat <<EOF >~/.mrtrust
~/.config/mr/.mrconfig
~/.config/mr.sec/.mrconfig
EOF
fi

div ############################################################

echo "Setting up mr config ..."

if [ -e .mrconfig ]; then
    mr -r mr-config up
else
    mr -t -i bootstrap http://adamspiers.org/.mrconfig
fi

div ############################################################

up=$HOME/bin/up
unpack=$HOME/bin/unpack
# We need 'up' / 'unpack' installed first, so that the download
# plugin can unpack stow.
if [ -e $unpack ]; then
    echo "'unpack' utility already exists ..."
else
    echo "Downloading 'unpack' utility ..."
    curl -o $unpack https://raw.githubusercontent.com/aspiers/shell-env/master/bin/unpack
    chmod +x $unpack
fi

if [ -x $up ]; then
    echo "'up' utility already exists ..."
else
    ln -s unpack $up
fi

div ############################################################

# Stow won't stow into a directory containing a .stow marker.  Up to
# 2.4.1 it tested for the marker with -e, which on case-insensitive
# filesystems (the macOS default) also finds ~/.STOW, so stow refused
# to stow anything into ~.  Probe for that rather than checking the OS
# or stow's version.
stow_handles_dot_STOW () {
    probe=`mktemp -d "${TMPDIR:-/tmp}/stow-probe.XXXXXX"` || return 1
    mkdir -p "$probe/.STOW/pkg"
    touch "$probe/.STOW/.stow" "$probe/.STOW/pkg/file"
    probe_out=`stow -n -v -d "$probe/.STOW" -t "$probe" pkg 2>&1`
    rm -rf "$probe"
    ! echo "$probe_out" | grep -q 'skipping marked Stow directory'
}

# Until a stow release with that fix is available, build it from git.
install_stow_from_git () {
    stow_git=$third_party_git/stow
    if [ "`uname -s`" = Darwin ]; then
        for formula in autoconf automake texinfo; do
            if ! brew list --formula "$formula" >/dev/null 2>&1; then
                echo "Installing $formula via Homebrew ..."
                brew install "$formula"
            fi
        done
    fi
    which autoreconf >/dev/null 2>&1 ||
        fatal "Need autoreconf (autoconf/automake) to build stow from git"

    if ! [ -d "$stow_git" ]; then
        # This needs ssh access to GitHub, which a new machine may lack,
        # so fall back to an anonymous clone with the same remote name.
        mr -r stow checkout ||
            git clone -o github https://github.com/aspiers/stow.git "$stow_git"
    fi
    ( cd "$stow_git" &&
          autoreconf -i &&
          ./configure --prefix="$HOME" &&
          make install )
    hash -r
}

# We need stow installed first, so that the other
# repos can stow themselves.
if which stow >&/dev/null; then
    echo "stow already installed"
else
    echo "Installing stow-release ..."
    mr -r stow-release checkout

    if ! which stow >&/dev/null; then
        echo "stow installation failed; aborting." >&2
        exit 1
    fi
fi

if ! stow_handles_dot_STOW; then
    echo "`which stow` mistakes ~/.STOW for a .stow marker on this filesystem."
    echo "Building stow from git instead ..."
    install_stow_from_git
    stow_handles_dot_STOW ||
        fatal "`which stow` still mistakes ~/.STOW for a .stow marker; aborting."
fi
echo "Using `which stow`"

if [ -e $up -a ! -L $up ]; then
    echo "Removing temporary $up"
    rm $up
fi

div ############################################################

echo "Checking for files which distros are likely to provide ..."

for skelfile in \
    .profile .bashrc .bash_profile .inputrc .zshrc .emacs \
    .gnupg/{{pub,sec}ring,trustdb}.gpg
do
    if [ -e "$skelfile" -a ! -L "$skelfile" ]; then
        cat <<EOF >&2
Warning: $skelfile exists but is not a symlink.
This will cause conflicts when stowing shell-env.
Please correct now - launching a subshell ...

EOF
        $SHELL || fatal "Subshell failed; aborting."
    fi
done

div ############################################################

echo "Prevent accidental folding ASAP via ANTIFOLD ..."
mr -i -r ANTIFOLD up

div ############################################################

# shell-env is needed by mr-util for zrec

# Avoid Stow conflicts
rm -f $up $unpack

mr_update_stow_fixups shell-env

echo "Running mr fixups ..."
mr -i -r mr fixups

div ############################################################

# Private repo definitions live in mr.sec, so get it before any of
# them are needed.  mr skips it on machines without the secure property.
echo "Retrieving private mr config ..."
mr_update_stow_fixups mr-config.sec

div ############################################################

# Check out some packages to bootstrap ssh config.  This will add
# extra stuff to the config but keep our ControlMaster / ControlPath
# bits so that passwordless ssh still works.

mr_update_stow_fixups ssh
mr_update_stow_fixups_sec ssh.adam_spiers.sec
mr_update_stow_fixups mr-util git-config

echo "Removing $ssh_bootstrap_conf and rebuilding ssh config ..."
rm $ssh_bootstrap_conf
~/.cfg-post.d/ssh

# What matters is reaching $git_host, not a key file on disk: a
# forwarded agent or the ControlMaster started above works just as well.
while ! ssh-add -l >/dev/null 2>&1 &&
      ! ssh -O check $git_user_at_host >/dev/null 2>&1; do
    echo "No ssh agent identities and no ssh master to $git_user_at_host;"
    echo "load or forward a key now, and exit shell when done ..."
    $SHELL
done

div ############################################################

echo "Installing other core dependencies ..."
mr_update_stow_fixups shell-env.adam_spiers.pub
mr_update_stow_fixups_sec shell-env.adam_spiers.sec

# Get moosehall-git-URL-rewriters.
mr_update_stow_fixups moosehall+shell-env

source ~/lib/libhost.sh  # from shell-env
read_localhost_nickname
# Same test as mr's not_moosehall skipper: non-moosehall hosts
# (e.g. remote servers) never get moosehall+shell-env, so waiting
# for ~/etc/hosts-moosehall there would loop forever.
if grep -q '^moosehall$' ~/.localhost-props; then
    while ! grep "$localhost_nickname" ~/etc/hosts-moosehall; do
        echo "$localhost_nickname not found in ~/etc/hosts-moosehall"
        echo "Please follow steps in TweaksForAll.org, and exit shell when done ..."
        $SHELL
        mrupc moosehall+shell-env
    done
fi

mr_update_stow_fixups git.adam_spiers.pub

mr_update_stow_fixups moosehall+ssh.pub
mr_update_stow_fixups_sec moosehall+ssh.sec

div ############################################################

# Everything above is needed for the rest to work.  From here on, a
# failed package is recorded and reported at the end, rather than
# stopping the clone of every repository after it.
keep_going=1
failed=

echo "Installing 05-basic ..."
mr_update_stow_fixups desktop-config screenrc git-annex.static

div ############################################################

echo "Bootstrapping emacs ..."
mr_update_stow_fixups emacs

div ############################################################

echo "Installing important stuff from 10-moosehall ..."
mr_update_stow_fixups moosehall+{xsession,watchlogs.pub,ldap.pub}
mr_update_stow_fixups_sec moosehall+ldap.sec

div ############################################################

echo "Installing important stuff from 12-CLI ..."
mr_update_stow_fixups lftp fastdup xdiskusage lnav lnav-formats
mr_update_stow_fixups_sec weechat-config

div ############################################################

echo "Installing important stuff from 20-Xorg ..."
mr_update_stow_fixups fonts solarized graphics audio watchlogs xkb

div ############################################################

echo "Running mr up for everything else ..."
# mr carries on past a failing repository but still exits non-zero.
mr -s up || failed="$failed (mr up)"

echo "Running mr stow for everything else ..."
mr -s -i stow || failed="$failed (mr stow)"

echo "Running mr fix for everything else ..."
mr -s -i fix || failed="$failed (mr fix)"

if [ -n "$failed" ]; then
    echo
    echo "Failed:$failed"
fi

cat <<EOF

Now fix the above errors and also run:

  ( cd && mr remotes )
EOF
