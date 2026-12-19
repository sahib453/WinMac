// Discord Rich Presence.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Discord Rich Presence over Discord's local IPC Unix socket (ported from BareMetalVI).
// Off by default; set WINMAC_DISCORD_RPC=1 to enable.
// Override application ID with WINMAC_DISCORD_CLIENT_ID if desired.
static const char *DISCORD_DEFAULT_CLIENT_ID = "1582337420421111902";
static _Atomic int discord_rpc_running = 0;
static _Atomic int discord_rpc_stop_flag = 0;
static pthread_t discord_rpc_tid;

static int discord_write_all(int fd, const void *buf, size_t len)
{
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static int discord_read_exact(int fd, void *buf, size_t len)
{
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = recv(fd, p, len, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static int discord_write_frame(int fd, uint32_t opcode, const char *payload, size_t len)
{
    uint8_t hdr[8];
    hdr[0] = (uint8_t)(opcode & 0xffu);
    hdr[1] = (uint8_t)((opcode >> 8) & 0xffu);
    hdr[2] = (uint8_t)((opcode >> 16) & 0xffu);
    hdr[3] = (uint8_t)((opcode >> 24) & 0xffu);
    uint32_t l32 = (uint32_t)len;
    hdr[4] = (uint8_t)(l32 & 0xffu);
    hdr[5] = (uint8_t)((l32 >> 8) & 0xffu);
    hdr[6] = (uint8_t)((l32 >> 16) & 0xffu);
    hdr[7] = (uint8_t)((l32 >> 24) & 0xffu);
    if (discord_write_all(fd, hdr, sizeof(hdr)) < 0) return -1;
    if (len > 0 && discord_write_all(fd, payload, len) < 0) return -1;
    return 0;
}

static int discord_read_frame(int fd, uint32_t *op_out, char *buf, size_t cap, size_t *len_out)
{
    uint8_t hdr[8];
    if (discord_read_exact(fd, hdr, sizeof(hdr)) < 0) return -1;
    uint32_t op = (uint32_t)hdr[0] | ((uint32_t)hdr[1] << 8) | ((uint32_t)hdr[2] << 16) | ((uint32_t)hdr[3] << 24);
    uint32_t len = (uint32_t)hdr[4] | ((uint32_t)hdr[5] << 8) | ((uint32_t)hdr[6] << 16) | ((uint32_t)hdr[7] << 24);
    if (len > 1024u * 1024u) return -1;
    size_t keep = len < cap ? len : cap;
    if (keep > 0 && discord_read_exact(fd, buf, keep) < 0) return -1;
    size_t rem = len - keep;
    uint8_t drain[256];
    while (rem > 0) {
        size_t chunk = rem < sizeof(drain) ? rem : sizeof(drain);
        if (discord_read_exact(fd, drain, chunk) < 0) return -1;
        rem -= chunk;
    }
    if (op_out) *op_out = op;
    if (len_out) *len_out = keep;
    return 0;
}

static void discord_escape_json(const char *src, char *dst, size_t cap)
{
    size_t o = 0;
    for (const char *p = src; p && *p && o + 2 < cap; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '"' || c == '\\') { dst[o++] = '\\'; dst[o++] = (char)c; }
        else if (c == '\n') { dst[o++] = '\\'; dst[o++] = 'n'; }
        else if (c == '\r') { dst[o++] = '\\'; dst[o++] = 'r'; }
        else if (c == '\t') { dst[o++] = '\\'; dst[o++] = 't'; }
        else if (c < 0x20) { dst[o++] = ' '; }
        else { dst[o++] = (char)c; }
    }
    if (cap > 0) dst[o] = '\0';
}

static int discord_connect_socket(const char *path)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct timeval tv;
    tv.tv_sec = 2;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    int nosig = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) { close(fd); return -1; }
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int discord_connect_and_handshake(const char *client_id)
{
    char darwin_tmp[PATH_MAX] = {0};
    confstr(_CS_DARWIN_USER_TEMP_DIR, darwin_tmp, sizeof(darwin_tmp));
    const char *dirs[5] = {
        getenv("XDG_RUNTIME_DIR"),
        getenv("TMPDIR"),
        darwin_tmp[0] ? darwin_tmp : NULL,
        "/tmp",
        NULL
    };
    char cid_esc[128], hello[256], resp[1024];
    discord_escape_json(client_id, cid_esc, sizeof(cid_esc));
    int hlen = snprintf(hello, sizeof(hello), "{\"v\":1,\"client_id\":\"%s\"}", cid_esc);
    if (hlen <= 0) return -1;

    for (int d = 0; d < 4; d++) {
        if (!dirs[d] || !dirs[d][0]) continue;
        size_t dlen = strlen(dirs[d]);
        const char *sep = (dlen > 0 && dirs[d][dlen - 1] == '/') ? "" : "/";
        for (int i = 0; i < 10 && !atomic_load(&discord_rpc_stop_flag); i++) {
            char path[PATH_MAX];
            snprintf(path, sizeof(path), "%s%sdiscord-ipc-%d", dirs[d], sep, i);
            int fd = discord_connect_socket(path);
            if (fd < 0) continue;
            uint32_t op = 0;
            size_t rlen = 0;
            if (discord_write_frame(fd, 0, hello, (size_t)hlen) == 0 &&
                discord_read_frame(fd, &op, resp, sizeof(resp), &rlen) == 0 && op == 1) {
                return fd;
            }
            close(fd);
        }
    }
    return -1;
}

// Menus and loading screens usually stop submitting temporal scene frames.
static _Atomic uint64_t discord_scene_ns;
static int discord_playing(void)
{
    uint64_t last = atomic_load(&discord_scene_ns);
    return last && now_ns() - last < 3000000000ULL;
}

static void *discord_rpc_loop(void *arg)
{
    (void)arg;
    const char *env_cid = getenv("WINMAC_DISCORD_CLIENT_ID");
    const char *client_id = (env_cid && env_cid[0]) ? env_cid : DISCORD_DEFAULT_CLIENT_ID;
    long long start_epoch = (long long)time(NULL);
    unsigned int pid = (unsigned int)getpid();
    uint64_t nonce = 1;
    int fd = -1;

    while (!atomic_load(&discord_rpc_stop_flag)) {
        if (fd < 0) {
            fd = discord_connect_and_handshake(client_id);
            if (fd >= 0) {
                fprintf(stderr, "winmac_metal: Discord RPC connected (client_id=%s)\n", client_id);
            }
        }
        int playing = discord_playing();
        if (fd >= 0) {
            char payload[768], resp[1024];
            int plen = snprintf(payload, sizeof(payload),
                "{\"cmd\":\"SET_ACTIVITY\",\"args\":{\"pid\":%u,\"activity\":{\"details\":\"WinMac - %s\",\"timestamps\":{\"start\":%lld}}},\"nonce\":\"%llu\"}",
                pid, playing ? "Playing" : "Menus", start_epoch, (unsigned long long)nonce++);
            uint32_t op = 0;
            size_t rlen = 0;
            int ok = (plen > 0 && discord_write_frame(fd, 1, payload, (size_t)plen) == 0 &&
                      discord_read_frame(fd, &op, resp, sizeof(resp), &rlen) == 0);
            if (ok && op == 3) {
                ok = (discord_write_frame(fd, 4, resp, rlen) == 0);
            } else if (ok && op == 2) {
                ok = 0;
            }
            if (!ok) {
                close(fd);
                fd = -1;
            }
        }
        for (int i = 0; i < 60 && !atomic_load(&discord_rpc_stop_flag); i++) {
            usleep(250000);
            if (fd >= 0 && playing != discord_playing()) break;
        }
    }

    if (fd >= 0) {
        char clear[256];
        int clen = snprintf(clear, sizeof(clear),
            "{\"cmd\":\"SET_ACTIVITY\",\"args\":{\"pid\":%u,\"activity\":null},\"nonce\":\"%llu\"}",
            pid, (unsigned long long)nonce++);
        if (clen > 0) discord_write_frame(fd, 1, clear, (size_t)clen);
        discord_write_frame(fd, 2, "{}", 2);
        close(fd);
    }
    return NULL;
}

static void discord_rpc_stop(void)
{
    if (!atomic_exchange(&discord_rpc_running, 0)) return;
    atomic_store(&discord_rpc_stop_flag, 1);
    pthread_join(discord_rpc_tid, NULL);
}

static void discord_rpc_start(void)
{
    const char *v = getenv("WINMAC_DISCORD_RPC");
    if (!v || strcmp(v, "1") != 0) return;
    if (atomic_exchange(&discord_rpc_running, 1)) return;
    atomic_store(&discord_rpc_stop_flag, 0);
    if (pthread_create(&discord_rpc_tid, NULL, discord_rpc_loop, NULL) != 0) {
        atomic_store(&discord_rpc_running, 0);
        return;
    }
    atexit(discord_rpc_stop);
}
