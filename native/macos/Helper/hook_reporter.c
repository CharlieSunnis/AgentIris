#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#define MAX_INPUT_BYTES 131072
#define STR_BUF_LEN 512

static void emit_stdout(const char *fmt) {
    if (fmt && strcmp(fmt, "cursor") == 0) {
        fputs("{\"continue\":true}\n", stdout);
    } else if (fmt && strcmp(fmt, "gemini") == 0) {
        fputs("{\"decision\":\"allow\"}\n", stdout);
    } else {
        fputs("{}\n", stdout);
    }
    fflush(stdout);
}

static size_t read_stdin_nonblocking(char *buf, size_t max_len) {
    if (isatty(STDIN_FILENO)) {
        return 0;
    }
    int flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK);
    }

    size_t total = 0;
    struct pollfd pfd;
    pfd.fd = STDIN_FILENO;
    pfd.events = POLLIN;

    // Wait at most 12ms for initial data (returns in 0ms if EOF or data is already queued).
    int wait_ms = 12;
    while (total + 1 < max_len) {
        pfd.revents = 0;
        int rc = poll(&pfd, 1, wait_ms);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (rc == 0) {
            break;
        }
        if (pfd.revents & (POLLIN | POLLHUP)) {
            ssize_t n = read(STDIN_FILENO, buf + total, max_len - 1 - total);
            if (n > 0) {
                total += (size_t)n;
                wait_ms = 8; // Short follow-up window for remaining pipe chunks
                continue;
            }
            if (n == 0) {
                break; // EOF
            }
            if (errno == EINTR) {
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                if (total > 0) break;
                continue;
            }
            break;
        }
        if (pfd.revents & (POLLERR | POLLNVAL)) {
            break;
        }
    }
    buf[total] = '\0';
    return total;
}

static const char *skip_ws(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    return p;
}

// Parses a JSON string starting at opening '"' and advances *cursor past closing '"'.
static bool parse_json_string(const char **cursor, char *out, size_t out_len) {
    const char *p = *cursor;
    if (*p != '"') return false;
    p++;
    size_t w = 0;
    while (*p && *p != '"') {
        unsigned char c = (unsigned char)*p++;
        if (c == '\\' && *p) {
            char esc = *p++;
            switch (esc) {
                case '"':  c = '"'; break;
                case '\\': c = '\\'; break;
                case '/':  c = '/'; break;
                case 'b':  c = '\b'; break;
                case 'f':  c = '\f'; break;
                case 'n':  c = '\n'; break;
                case 'r':  c = '\r'; break;
                case 't':  c = '\t'; break;
                case 'u': {
                    unsigned int code = 0;
                    int ok = 1;
                    for (int i = 0; i < 4; i++) {
                        char h = p[i];
                        if (!isxdigit((unsigned char)h)) { ok = 0; break; }
                        code <<= 4;
                        if (h >= '0' && h <= '9') code |= (unsigned int)(h - '0');
                        else if (h >= 'a' && h <= 'f') code |= (unsigned int)(h - 'a' + 10);
                        else code |= (unsigned int)(h - 'A' + 10);
                    }
                    if (ok) {
                        p += 4;
                        // Decode UTF-16 surrogate pairs (e.g. emoji in workspace paths) into valid 4-byte UTF-8.
                        if (code >= 0xD800 && code <= 0xDBFF && p[0] == '\\' && p[1] == 'u') {
                            unsigned int low = 0;
                            int low_ok = 1;
                            for (int j = 0; j < 4; j++) {
                                char lh = p[2 + j];
                                if (!isxdigit((unsigned char)lh)) { low_ok = 0; break; }
                                low <<= 4;
                                if (lh >= '0' && lh <= '9') low |= (unsigned int)(lh - '0');
                                else if (lh >= 'a' && lh <= 'f') low |= (unsigned int)(lh - 'a' + 10);
                                else low |= (unsigned int)(lh - 'A' + 10);
                            }
                            if (low_ok && low >= 0xDC00 && low <= 0xDFFF) {
                                p += 6;
                                code = 0x10000 + (((code - 0xD800) << 10) | (low - 0xDC00));
                            }
                        }
                        if (code < 0x80) {
                            if (out && w + 1 < out_len) out[w++] = (char)code;
                        } else if (code < 0x800) {
                            if (out && w + 2 < out_len) {
                                out[w++] = (char)(0xC0 | (code >> 6));
                                out[w++] = (char)(0x80 | (code & 0x3F));
                            }
                        } else if (code < 0x10000) {
                            if (out && w + 3 < out_len) {
                                out[w++] = (char)(0xE0 | (code >> 12));
                                out[w++] = (char)(0x80 | ((code >> 6) & 0x3F));
                                out[w++] = (char)(0x80 | (code & 0x3F));
                            }
                        } else if (code <= 0x10FFFF) {
                            if (out && w + 4 < out_len) {
                                out[w++] = (char)(0xF0 | (code >> 18));
                                out[w++] = (char)(0x80 | ((code >> 12) & 0x3F));
                                out[w++] = (char)(0x80 | ((code >> 6) & 0x3F));
                                out[w++] = (char)(0x80 | (code & 0x3F));
                            }
                        }
                        continue;
                    }
                    c = 'u';
                    break;
                }
                default: c = (unsigned char)esc; break;
            }
        }
        if (out && w + 1 < out_len) {
            out[w++] = (char)c;
        }
    }
    if (*p == '"') p++;
    if (out && out_len > 0) out[w] = '\0';
    *cursor = p;
    return true;
}

static const char *skip_json_value(const char *p) {
    p = skip_ws(p);
    if (*p == '"') {
        parse_json_string(&p, NULL, 0);
        return p;
    }
    if (*p == '{' || *p == '[') {
        char stack[64];
        int sp = 0;
        stack[sp++] = (*p == '{') ? '}' : ']';
        p++;
        while (*p && sp > 0) {
            if (*p == '"') {
                parse_json_string(&p, NULL, 0);
            } else if (*p == '{' || *p == '[') {
                if (sp < (int)sizeof(stack)) {
                    stack[sp++] = (*p == '{') ? '}' : ']';
                } else {
                    while (*p) p++;
                    return p;
                }
                p++;
            } else if (*p == '}' || *p == ']') {
                if (stack[sp - 1] != *p) {
                    while (*p) p++;
                    return p;
                }
                sp--;
                p++;
            } else {
                p++;
            }
        }
        return p;
    }
    while (*p && *p != ',' && *p != '}' && *p != ']' && !isspace((unsigned char)*p)) {
        p++;
    }
    return p;
}

typedef struct {
    char conversation_id[STR_BUF_LEN];
    char session_id[STR_BUF_LEN];
    char conversation_id_snake[STR_BUF_LEN];
    char cwd[STR_BUF_LEN];
    char workspace_path0[STR_BUF_LEN];
    char notification_type[STR_BUF_LEN];
    char type[STR_BUF_LEN];
    char hook_event_name[STR_BUF_LEN];
    char hook_event_name_snake[STR_BUF_LEN];
    char tool_call_name[STR_BUF_LEN];
    char tool_name[STR_BUF_LEN];
    char termination_reason[STR_BUF_LEN];
    bool fully_idle_is_false;
    bool parsed_object;
} HookData;

static void parse_tool_call_object(const char **cursor, HookData *hd) {
    const char *p = skip_ws(*cursor);
    if (*p != '{') {
        *cursor = skip_json_value(p);
        return;
    }
    p++;
    while (*p) {
        p = skip_ws(p);
        if (*p == '}') { p++; break; }
        if (*p == ',') { p++; continue; }
        char key[128];
        if (!parse_json_string(&p, key, sizeof(key))) break;
        p = skip_ws(p);
        if (*p != ':') break;
        p = skip_ws(p + 1);
        if (strcmp(key, "name") == 0 && *p == '"') {
            parse_json_string(&p, hd->tool_call_name, sizeof(hd->tool_call_name));
        } else {
            p = skip_json_value(p);
        }
    }
    *cursor = p;
}

static void parse_first_string_array(const char **cursor, char *out, size_t out_len) {
    const char *p = skip_ws(*cursor);
    if (*p != '[') {
        *cursor = skip_json_value(p);
        return;
    }
    const char *end = skip_json_value(p);
    p = skip_ws(p + 1);
    if (*p == '"') {
        parse_json_string(&p, out, out_len);
    }
    *cursor = end;
}

static bool parse_top_object(const char *raw, HookData *hd) {
    if (!raw) return false;
    const char *p = skip_ws(raw);
    if (*p != '{') return false;
    p++;
    hd->parsed_object = true;

    while (*p) {
        p = skip_ws(p);
        if (*p == '}') { p++; break; }
        if (*p == ',') { p++; continue; }
        char key[128];
        if (!parse_json_string(&p, key, sizeof(key))) break;
        p = skip_ws(p);
        if (*p != ':') break;
        p = skip_ws(p + 1);

        if (strcmp(key, "conversationId") == 0 && *p == '"') {
            parse_json_string(&p, hd->conversation_id, sizeof(hd->conversation_id));
        } else if (strcmp(key, "session_id") == 0 && *p == '"') {
            parse_json_string(&p, hd->session_id, sizeof(hd->session_id));
        } else if (strcmp(key, "conversation_id") == 0 && *p == '"') {
            parse_json_string(&p, hd->conversation_id_snake, sizeof(hd->conversation_id_snake));
        } else if (strcmp(key, "cwd") == 0 && *p == '"') {
            parse_json_string(&p, hd->cwd, sizeof(hd->cwd));
        } else if (strcmp(key, "workspacePaths") == 0 && *p == '[') {
            parse_first_string_array(&p, hd->workspace_path0, sizeof(hd->workspace_path0));
        } else if (strcmp(key, "notification_type") == 0 && *p == '"') {
            parse_json_string(&p, hd->notification_type, sizeof(hd->notification_type));
        } else if (strcmp(key, "type") == 0 && *p == '"') {
            parse_json_string(&p, hd->type, sizeof(hd->type));
        } else if (strcmp(key, "hookEventName") == 0 && *p == '"') {
            parse_json_string(&p, hd->hook_event_name, sizeof(hd->hook_event_name));
        } else if (strcmp(key, "hook_event_name") == 0 && *p == '"') {
            parse_json_string(&p, hd->hook_event_name_snake, sizeof(hd->hook_event_name_snake));
        } else if (strcmp(key, "toolCall") == 0 && *p == '{') {
            parse_tool_call_object(&p, hd);
        } else if (strcmp(key, "tool_name") == 0 && *p == '"') {
            parse_json_string(&p, hd->tool_name, sizeof(hd->tool_name));
        } else if (strcmp(key, "terminationReason") == 0 && *p == '"') {
            parse_json_string(&p, hd->termination_reason, sizeof(hd->termination_reason));
        } else if (strcmp(key, "fullyIdle") == 0) {
            if (strncmp(p, "false", 5) == 0) {
                hd->fully_idle_is_false = true;
            }
            p = skip_json_value(p);
        } else {
            p = skip_json_value(p);
        }
    }
    return true;
}

static size_t json_escape(const char *src, char *dst, size_t dst_len) {
    size_t w = 0;
    for (const unsigned char *p = (const unsigned char *)src; p && *p && w + 7 < dst_len; p++) {
        unsigned char c = *p;
        if (c == '"' || c == '\\') {
            dst[w++] = '\\';
            dst[w++] = (char)c;
        } else if (c == '\n') {
            dst[w++] = '\\'; dst[w++] = 'n';
        } else if (c == '\r') {
            dst[w++] = '\\'; dst[w++] = 'r';
        } else if (c == '\t') {
            dst[w++] = '\\'; dst[w++] = 't';
        } else if (c < 0x20) {
            w += (size_t)snprintf(dst + w, dst_len - w, "\\u%04x", c);
        } else {
            dst[w++] = (char)c;
        }
    }
    if (dst_len > 0) {
        // Ensure truncation never splits a multi-byte UTF-8 sequence in half.
        while (w > 0 && ((unsigned char)dst[w - 1] & 0xC0) == 0x80) {
            size_t seq_start = w - 1;
            while (seq_start > 0 && ((unsigned char)dst[seq_start] & 0xC0) == 0x80) {
                seq_start--;
            }
            unsigned char lead = (unsigned char)dst[seq_start];
            size_t expected = (lead >= 0xF0) ? 4 : (lead >= 0xE0) ? 3 : (lead >= 0xC0) ? 2 : 1;
            if (w - seq_start < expected) {
                w = seq_start;
            }
            break;
        }
        if (w > 0 && ((unsigned char)dst[w - 1] & 0xC0) == 0xC0) {
            w--;
        }
        dst[w] = '\0';
    }
    return w;
}

static void extract_project_name(const char *raw_cwd, char *out, size_t out_len) {
    out[0] = '\0';
    if (!raw_cwd || !raw_cwd[0]) return;
    size_t len = strlen(raw_cwd);
    while (len > 0 && (raw_cwd[len - 1] == '/' || raw_cwd[len - 1] == '\\')) {
        len--;
    }
    if (len == 0) return;
    size_t start = len;
    while (start > 0 && raw_cwd[start - 1] != '/' && raw_cwd[start - 1] != '\\') {
        start--;
    }
    size_t base_len = len - start;
    if (base_len == 0) return;
    if ((base_len == 1 && raw_cwd[start] == '.') ||
        (base_len == 2 && raw_cwd[start] == '.' && raw_cwd[start + 1] == '.')) {
        return;
    }
    // Truncate to at most 40 bytes (aligning cleanly on UTF-8 boundary).
    size_t max_copy = out_len - 1;
    if (max_copy > 40) max_copy = 40;
    size_t copy_len = base_len < max_copy ? base_len : max_copy;
    if (copy_len < base_len) {
        while (copy_len > 0 && ((unsigned char)raw_cwd[start + copy_len] & 0xC0) == 0x80) {
            copy_len--;
        }
    }
    memcpy(out, raw_cwd + start, copy_len);
    out[copy_len] = '\0';
}

static bool send_all(int fd, const char *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, buf + sent, len - sent, 0);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        return false;
    }
    return true;
}

static void post_local_hook(const char *body, size_t body_len) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return;

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(4789);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc < 0 && errno != EINPROGRESS) {
        close(fd);
        return;
    }
    if (rc < 0) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        if (poll(&pfd, 1, 200) <= 0) {
            close(fd);
            return;
        }
        int so_err = 0;
        socklen_t slen = sizeof(so_err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) < 0 || so_err != 0) {
            close(fd);
            return;
        }
    }

    // Restore blocking mode with tight 200ms send/recv timeouts.
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags);
    struct timeval tv = { .tv_sec = 0, .tv_usec = 200000 };
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    char header[512];
    int hlen = snprintf(
        header, sizeof(header),
        "POST /hook HTTP/1.1\r\n"
        "Host: 127.0.0.1:4789\r\n"
        "Content-Type: application/json\r\n"
        "X-AgentIris: 1\r\n"
        "Content-Length: %zu\r\n"
        "Connection: close\r\n\r\n",
        body_len
    );
    if (hlen > 0 && (size_t)hlen < sizeof(header)) {
        if (send_all(fd, header, (size_t)hlen) && send_all(fd, body, body_len)) {
            char resp[256];
            ssize_t r;
            do {
                r = recv(fd, resp, sizeof(resp), 0);
            } while (r < 0 && errno == EINTR);
        }
    }
    close(fd);
}

static bool is_decision_tool(const char *tool) {
    return strcmp(tool, "AskUserQuestion") == 0
        || strcmp(tool, "ask_question") == 0
        || strcmp(tool, "ask_user_question") == 0
        || strcmp(tool, "notify_user") == 0
        || strcmp(tool, "request_user_input") == 0;
}

static bool is_waiting_ntype(const char *ntype) {
    return strcmp(ntype, "permission_prompt") == 0
        || strcmp(ntype, "agent_needs_input") == 0
        || strcmp(ntype, "ToolPermission") == 0;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    const char *agent = (argc > 1 && argv[1][0]) ? argv[1] : "agent";
    const char *state = (argc > 2 && argv[2][0]) ? argv[2] : "working";
    const char *fmt   = (argc > 3 && argv[3][0]) ? argv[3] : "empty";

    HookData hd;
    memset(&hd, 0, sizeof(hd));

    // If extra JSON argument is already passed via argv (e.g. Codex CLI), parse it directly without waiting on stdin.
    for (int i = 4; i < argc; i++) {
        if (parse_top_object(argv[i], &hd)) {
            break;
        }
    }
    if (!hd.parsed_object) {
        char *raw = (char *)malloc(MAX_INPUT_BYTES);
        if (raw) {
            size_t n = read_stdin_nonblocking(raw, MAX_INPUT_BYTES);
            if (n > 0) {
                parse_top_object(raw, &hd);
            }
            free(raw);
        }
    }

    const char *session = hd.conversation_id[0] ? hd.conversation_id
                        : hd.session_id[0] ? hd.session_id
                        : hd.conversation_id_snake[0] ? hd.conversation_id_snake
                        : hd.cwd[0] ? hd.cwd
                        : "default";

    const char *raw_cwd = hd.cwd[0] ? hd.cwd : hd.workspace_path0;
    char project[128];
    extract_project_name(raw_cwd, project, sizeof(project));

    const char *ntype = hd.notification_type[0] ? hd.notification_type : hd.type;
    const char *ev_name = hd.hook_event_name[0] ? hd.hook_event_name : hd.hook_event_name_snake;
    const char *tool_name = hd.tool_call_name[0] ? hd.tool_call_name : hd.tool_name;
    const char *detail = tool_name[0] ? tool_name : (ev_name[0] ? ev_name : ntype);

    bool skip_send = false;
    if (strcmp(ntype, "idle_prompt") == 0 || strcmp(ntype, "auth_success") == 0) {
        skip_send = true;
    } else if (strcmp(state, "done") == 0 && hd.fully_idle_is_false) {
        skip_send = true;
    } else if (strcmp(state, "done") == 0 && strcasecmp(hd.termination_reason, "ERROR") == 0) {
        state = "error";
    } else if (strcmp(state, "working") == 0 && strcmp(ev_name, "PreToolUse") == 0 && is_decision_tool(tool_name)) {
        state = "waiting";
    } else if (strcmp(state, "waiting") == 0 && ntype[0] != '\0' && !is_waiting_ntype(ntype)) {
        skip_send = true;
    }

    if (!skip_send) {
        char e_agent[256], e_state[128], e_session[1024], e_detail[1024], e_project[256];
        json_escape(agent, e_agent, sizeof(e_agent));
        json_escape(state, e_state, sizeof(e_state));
        json_escape(session, e_session, sizeof(e_session));
        json_escape(detail, e_detail, sizeof(e_detail));
        json_escape(project, e_project, sizeof(e_project));

        char payload[3200];
        int plen = snprintf(
            payload, sizeof(payload),
            "{\"agent\":\"%s\",\"state\":\"%s\",\"session\":\"%s\",\"detail\":\"%s\",\"project\":\"%s\"}",
            e_agent, e_state, e_session, e_detail, e_project
        );
        if (plen > 0 && (size_t)plen < sizeof(payload)) {
            post_local_hook(payload, (size_t)plen);
        }
    }

    emit_stdout(fmt);
    return 0;
}
