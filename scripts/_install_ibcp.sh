IBCP_ZIP_PATH="$IBCP_DIR/$IBCP_ZIP_FN"

source $(dirname "$BASH_SOURCE")/_env.sh
source $(dirname "$BASH_SOURCE")/_utils.sh

function _ibcp_exec_exists {
    local _ret=''
    if [ -f "$IBCP_DIR/$IBCP_EXEC" ]; then
        _ret=true
    fi
    echo "$_ret"
}

function _ibcp_zip_exists {
    local _ret=''
    if [ -f "$IBCP_DIR/$IBCP_ZIP_FN" ]; then
        _ret=true
    fi
    echo "$_ret"
}

function _install_ibcp {
    # Early exit if IBCP is already installed
    ex=$(_ibcp_exec_exists)
    if [ "$ex" = true ]; then
        _succeeded "• found IBCP at $IBCP_DIR/$IBCP_EXEC.\n"
        return 0
    fi

MSG="----------------------------
 IB Client Portal Installation $1
----------------------------
"
    _info "$MSG"
    _info "• will install into $IBCP_DIR\n"

    sudo mkdir -p "$IBCP_DIR"
    sudo chown ibcp:ibcp "$IBCP_DIR"

    ex=$(_ibcp_zip_exists)
    if [ "$ex" = true ]; then
        _info "• will use the existing archive: $IBCP_ZIP_PATH ...\n"
    else
        URL="$IBCP_DOWNLOAD_URL"
        _info "• downloading from $URL ...\n"
        curl -kfL "$URL" -# -o "$IBCP_ZIP_PATH"
    fi

    if ! unzip -tq "$IBCP_ZIP_PATH" > /dev/null; then
        _err "• downloaded archive is corrupt.\n"
        rm -f "$IBCP_ZIP_PATH"
        return 1
    fi

    cd "$IBCP_DIR"
    _info "• unpacking ...\n"
    if ! unzip -oq "$IBCP_ZIP_PATH"; then
        _err "• unpacking has failed.\n"
        rm -f "$IBCP_ZIP_PATH"
        return 1
    fi

    ex=$(_ibcp_exec_exists)
    if [ "$ex" = true ]; then
        _succeeded "• found IBCP at $IBCP_DIR/$IBCP_EXEC.\n"
        return 0
    fi

    _err "• installation has failed.\n"
    return 1
}
