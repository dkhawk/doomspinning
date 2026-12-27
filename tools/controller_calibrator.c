#include <SDL3/SDL.h>

#include <ctype.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PI_F 3.14159265f
#define WIN_W 1120
#define WIN_H 760

#define DEFAULT_MAPPING \
    "0300aed3050b00000045000031000000,ASUS Gamepad,a:b0,b:b1,x:b2,y:b3," \
    "back:b9,guide:b10,start:b8,leftstick:b6,rightstick:b7,leftshoulder:b4," \
    "rightshoulder:b5,dpup:h0.1,dpdown:h0.4,dpleft:h0.8,dpright:h0.2," \
    "leftx:a0,lefty:a1,rightx:a2,righty:a3,lefttrigger:a5,righttrigger:a4," \
    "platform:macOS,crc:d3ae,"

typedef struct {
    int lt_press_pct;
    int lt_hyst_pct;
    int rt_light_pct;
    int rt_press_pct;
    int rt_hyst_pct;

    int ls_inner_pct;
    int ls_outer_pct;
    int ls_center_x;
    int ls_center_y;

    int rs_inner_pct;
    int rs_outer_pct;
    int rs_center_x;
    int rs_center_y;

    char name[128];
    char guid[64];
    char vidpid[32];
    char mapping[512];
} Calibration;

typedef struct {
    bool active;
    bool prev_active;
    int fire_count;
    int peak_raw;
    float peak_pct;
} TriggerState;

typedef struct {
    int raw_x;
    int raw_y;
    float norm_x;
    float norm_y;
    float mag;
    float peak_mag;
    int state; /* 0 = idle, 1 = active, 2 = outer */
} StickState;

enum {
    SEL_LT_PRESS = 0,
    SEL_LT_HYST,
    SEL_RT_LIGHT,
    SEL_RT_PRESS,
    SEL_RT_HYST,
    SEL_LS_INNER,
    SEL_LS_OUTER,
    SEL_RS_INNER,
    SEL_RS_OUTER,
    NUM_SELECTIONS
};

typedef enum {
    MAP_BUTTON = 0,
    MAP_DPAD,
    MAP_STICK_AXIS,
    MAP_TRIGGER
} MapKind;

typedef struct {
    const char *sdl_key;
    const char *prompt;
    const char *hint;
    MapKind kind;
} MapStep;

static const MapStep kMapSteps[] = {
    {"a",             "Press: A (bottom face button)",             "South face button",                      MAP_BUTTON},
    {"b",             "Press: B (right face button)",              "East face button",                       MAP_BUTTON},
    {"x",             "Press: X (left face button)",               "West face button",                       MAP_BUTTON},
    {"y",             "Press: Y (top face button)",                "North face button",                      MAP_BUTTON},
    {"dpup",          "Press: D-PAD UP",                           "Top arrow on D-pad",                     MAP_DPAD},
    {"dpdown",        "Press: D-PAD DOWN",                         "Bottom arrow on D-pad",                  MAP_DPAD},
    {"dpleft",        "Press: D-PAD LEFT",                         "Left arrow on D-pad",                    MAP_DPAD},
    {"dpright",       "Press: D-PAD RIGHT",                        "Right arrow on D-pad",                   MAP_DPAD},
    {"leftshoulder",  "Press: LB / L1 (left bumper)",              "Upper left shoulder button",             MAP_BUTTON},
    {"rightshoulder", "Press: RB / R1 (right bumper)",             "Upper right shoulder button",            MAP_BUTTON},
    {"lefttrigger",   "Pull: LT / L2 (left trigger)",              "Lower left analog trigger",              MAP_TRIGGER},
    {"righttrigger",  "Pull: RT / R2 (right trigger)",             "Lower right analog trigger",             MAP_TRIGGER},
    {"leftstick",     "Click: L3 (press left stick IN)",           "Press straight down on left stick",      MAP_BUTTON},
    {"rightstick",    "Click: R3 (press right stick IN)",          "Press straight down on right stick",     MAP_BUTTON},
    {"back",          "Press: BACK / SELECT / VIEW",               "Left center menu button (if present)",   MAP_BUTTON},
    {"start",         "Press: START / MENU / PLAY",                "Right center menu button (if present)",  MAP_BUTTON},
    {"guide",         "Press: HOME / GUIDE (center logo)",         "Center logo button (if present)",        MAP_BUTTON},
    {"leftx",         "Push LEFT STICK -> RIGHT",                  "Push left stick horizontally right",     MAP_STICK_AXIS},
    {"lefty",         "Push LEFT STICK -> DOWN",                   "Push left stick straight down",          MAP_STICK_AXIS},
    {"rightx",        "Push RIGHT STICK -> RIGHT",                 "Push right stick horizontally right",    MAP_STICK_AXIS},
    {"righty",        "Push RIGHT STICK -> DOWN",                  "Push right stick straight down",         MAP_STICK_AXIS},
};
#define NUM_MAP_STEPS ((int)(sizeof(kMapSteps) / sizeof(kMapSteps[0])))

typedef struct {
    bool active;
    bool waiting_release;
    int step;
    char tokens[NUM_MAP_STEPS][24];
    int base_axes[16];
    bool base_btns[32];
    Uint8 base_hats[4];
    char last_captured[96];
} MapWizard;

static const char *g_cal_path = "controller-calibration.cfg";
static char g_woof_cfg_path[512] = "";
static char g_toast[256] = "";
static Uint64 g_toast_until = 0;

static void set_toast(const char *msg, Uint64 ms)
{
    snprintf(g_toast, sizeof(g_toast), "%s", msg);
    g_toast_until = SDL_GetTicks() + ms;
}

static void init_defaults(Calibration *cal)
{
    memset(cal, 0, sizeof(*cal));
    cal->lt_press_pct = 75;
    cal->lt_hyst_pct = 5;
    cal->rt_light_pct = 40;
    cal->rt_press_pct = 75;
    cal->rt_hyst_pct = 5;
    cal->ls_inner_pct = 15;
    cal->ls_outer_pct = 2;
    cal->rs_inner_pct = 15;
    cal->rs_outer_pct = 2;
    snprintf(cal->mapping, sizeof(cal->mapping), "%s", DEFAULT_MAPPING);
}

static int clamp_int(int v, int lo, int hi)
{
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static char *trim(char *s)
{
    while (*s && isspace((unsigned char)*s)) s++;
    size_t len = strlen(s);
    while (len > 0 && isspace((unsigned char)s[len - 1])) s[--len] = '\0';
    return s;
}

static bool load_woof_defaults(Calibration *cal)
{
    if (g_woof_cfg_path[0] == '\0') return false;
    FILE *f = fopen(g_woof_cfg_path, "r");
    if (!f) return false;

    char line[512];
    while (fgets(line, sizeof(line), f)) {
        char key[128];
        int val = 0;
        if (sscanf(line, "%127s %d", key, &val) == 2) {
            if (strcmp(key, "joy_trigger_light_deadzone") == 0) {
                cal->rt_light_pct = clamp_int(val, 0, 90);
            } else if (strcmp(key, "joy_trigger_deadzone") == 0) {
                cal->lt_press_pct = clamp_int(val, 0, 95);
                cal->rt_press_pct = clamp_int(val, 0, 95);
            } else if (strcmp(key, "joy_trigger_hysteresis") == 0) {
                cal->lt_hyst_pct = clamp_int(val, 0, 25);
                cal->rt_hyst_pct = clamp_int(val, 0, 25);
            } else if (strcmp(key, "joy_movement_inner_deadzone") == 0) {
                cal->ls_inner_pct = clamp_int(val, 0, 50);
            } else if (strcmp(key, "joy_movement_outer_deadzone") == 0) {
                cal->ls_outer_pct = clamp_int(val, 0, 30);
            } else if (strcmp(key, "joy_camera_inner_deadzone") == 0) {
                cal->rs_inner_pct = clamp_int(val, 0, 50);
            } else if (strcmp(key, "joy_camera_outer_deadzone") == 0) {
                cal->rs_outer_pct = clamp_int(val, 0, 30);
            }
        }
    }
    fclose(f);
    return true;
}

static bool load_calibration(Calibration *cal, const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) return false;

    char line[1024];
    while (fgets(line, sizeof(line), f)) {
        char *t = trim(line);
        if (*t == '\0' || *t == '#') continue;
        char *eq = strchr(t, '=');
        if (!eq) continue;
        *eq = '\0';
        char *k = trim(t);
        char *v = trim(eq + 1);

        if (strcmp(k, "lt_press_pct") == 0) cal->lt_press_pct = clamp_int(atoi(v), 0, 95);
        else if (strcmp(k, "lt_hysteresis_pct") == 0) cal->lt_hyst_pct = clamp_int(atoi(v), 0, 25);
        else if (strcmp(k, "rt_light_pct") == 0) cal->rt_light_pct = clamp_int(atoi(v), 0, 90);
        else if (strcmp(k, "rt_press_pct") == 0) cal->rt_press_pct = clamp_int(atoi(v), 0, 95);
        else if (strcmp(k, "rt_hysteresis_pct") == 0) cal->rt_hyst_pct = clamp_int(atoi(v), 0, 25);
        else if (strcmp(k, "ls_inner_pct") == 0) cal->ls_inner_pct = clamp_int(atoi(v), 0, 50);
        else if (strcmp(k, "ls_outer_pct") == 0) cal->ls_outer_pct = clamp_int(atoi(v), 0, 30);
        else if (strcmp(k, "ls_center_x") == 0) cal->ls_center_x = clamp_int(atoi(v), -16000, 16000);
        else if (strcmp(k, "ls_center_y") == 0) cal->ls_center_y = clamp_int(atoi(v), -16000, 16000);
        else if (strcmp(k, "rs_inner_pct") == 0) cal->rs_inner_pct = clamp_int(atoi(v), 0, 50);
        else if (strcmp(k, "rs_outer_pct") == 0) cal->rs_outer_pct = clamp_int(atoi(v), 0, 30);
        else if (strcmp(k, "rs_center_x") == 0) cal->rs_center_x = clamp_int(atoi(v), -16000, 16000);
        else if (strcmp(k, "rs_center_y") == 0) cal->rs_center_y = clamp_int(atoi(v), -16000, 16000);
        else if (strcmp(k, "name") == 0) snprintf(cal->name, sizeof(cal->name), "%s", v);
        else if (strcmp(k, "guid") == 0) snprintf(cal->guid, sizeof(cal->guid), "%s", v);
        else if (strcmp(k, "vendor_product") == 0) snprintf(cal->vidpid, sizeof(cal->vidpid), "%s", v);
        else if (strcmp(k, "mapping") == 0) snprintf(cal->mapping, sizeof(cal->mapping), "%s", v);
    }
    fclose(f);
    return true;
}

static bool save_calibration(const Calibration *cal, const char *path)
{
    FILE *f = fopen(path, "w");
    if (!f) return false;

    const char *mfi_env = getenv("SDL_JOYSTICK_MFI");
    fprintf(f, "# Controller Calibration Profile\n");
    fprintf(f, "# Saved by controller_calibrator\n");
    fprintf(f, "name = %s\n", cal->name[0] ? cal->name : "Unknown");
    fprintf(f, "guid = %s\n", cal->guid[0] ? cal->guid : "unknown");
    fprintf(f, "vendor_product = %s\n", cal->vidpid[0] ? cal->vidpid : "0x0000:0x0000");
    fprintf(f, "sdl_joystick_mfi = %s\n", mfi_env ? mfi_env : "0");
    if (cal->mapping[0]) {
        fprintf(f, "mapping = %s\n", cal->mapping);
    }
    fprintf(f, "\n# Analog Triggers (percent of full pull; release = press - hysteresis)\n");
    fprintf(f, "lt_press_pct = %d\n", cal->lt_press_pct);
    fprintf(f, "lt_hysteresis_pct = %d\n", cal->lt_hyst_pct);
    fprintf(f, "rt_light_pct = %d\n", cal->rt_light_pct);
    fprintf(f, "rt_press_pct = %d\n", cal->rt_press_pct);
    fprintf(f, "rt_hysteresis_pct = %d\n", cal->rt_hyst_pct);
    fprintf(f, "\n# Left Stick (percent deadzones + resting center offset in SDL units)\n");
    fprintf(f, "ls_inner_pct = %d\n", cal->ls_inner_pct);
    fprintf(f, "ls_outer_pct = %d\n", cal->ls_outer_pct);
    fprintf(f, "ls_center_x = %d\n", cal->ls_center_x);
    fprintf(f, "ls_center_y = %d\n", cal->ls_center_y);
    fprintf(f, "\n# Right Stick (percent deadzones + resting center offset in SDL units)\n");
    fprintf(f, "rs_inner_pct = %d\n", cal->rs_inner_pct);
    fprintf(f, "rs_outer_pct = %d\n", cal->rs_outer_pct);
    fprintf(f, "rs_center_x = %d\n", cal->rs_center_x);
    fprintf(f, "rs_center_y = %d\n", cal->rs_center_y);
    fclose(f);
    return true;
}

static bool save_to_woof_cfg(const Calibration *cal, char *note, size_t note_sz)
{
    if (g_woof_cfg_path[0] == '\0') {
        snprintf(note, note_sz, "woof.cfg path unavailable");
        return false;
    }
    FILE *in = fopen(g_woof_cfg_path, "r");
    if (!in) {
        snprintf(note, note_sz, "Could not open woof.cfg");
        return false;
    }

    size_t cap = 65536;
    size_t len = 0;
    char *buf = malloc(cap);
    if (!buf) {
        fclose(in);
        snprintf(note, note_sz, "Out of memory");
        return false;
    }
    buf[0] = '\0';

    int light_val = clamp_int(cal->rt_light_pct, 0, 90);
    int trig_val = clamp_int(cal->rt_press_pct, 0, 95);
    int hyst_val = clamp_int(cal->rt_hyst_pct, 0, 25);
    int ls_in = clamp_int(cal->ls_inner_pct, 0, 50);
    int ls_out = clamp_int(cal->ls_outer_pct, 0, 30);
    int rs_in = clamp_int(cal->rs_inner_pct, 0, 50);
    int rs_out = clamp_int(cal->rs_outer_pct, 0, 30);

    char line[1024];
    int updated = 0;
    while (fgets(line, sizeof(line), in)) {
        char out[1024];
        char key[128];
        if (sscanf(line, "%127s", key) == 1) {
            if (strcmp(key, "joy_trigger_light_deadzone") == 0) {
                snprintf(out, sizeof(out), "%-28s %d\n", key, light_val);
                updated++;
            } else if (strcmp(key, "joy_trigger_deadzone") == 0) {
                snprintf(out, sizeof(out), "%-28s %d\n", key, trig_val);
                updated++;
            } else if (strcmp(key, "joy_trigger_hysteresis") == 0) {
                snprintf(out, sizeof(out), "%-28s %d\n", key, hyst_val);
                updated++;
            } else if (strcmp(key, "joy_movement_inner_deadzone") == 0) {
                snprintf(out, sizeof(out), "%-28s %d\n", key, ls_in);
                updated++;
            } else if (strcmp(key, "joy_movement_outer_deadzone") == 0) {
                snprintf(out, sizeof(out), "%-28s %d\n", key, ls_out);
                updated++;
            } else if (strcmp(key, "joy_camera_inner_deadzone") == 0) {
                snprintf(out, sizeof(out), "%-28s %d\n", key, rs_in);
                updated++;
            } else if (strcmp(key, "joy_camera_outer_deadzone") == 0) {
                snprintf(out, sizeof(out), "%-28s %d\n", key, rs_out);
                updated++;
            } else {
                snprintf(out, sizeof(out), "%s", line);
            }
        } else {
            snprintf(out, sizeof(out), "%s", line);
        }

        size_t olen = strlen(out);
        if (len + olen + 1 > cap) {
            cap *= 2;
            char *nb = realloc(buf, cap);
            if (!nb) {
                free(buf);
                fclose(in);
                snprintf(note, note_sz, "Out of memory");
                return false;
            }
            buf = nb;
        }
        memcpy(buf + len, out, olen + 1);
        len += olen;
    }
    fclose(in);

    FILE *out_f = fopen(g_woof_cfg_path, "w");
    if (!out_f) {
        free(buf);
        snprintf(note, note_sz, "Could not write woof.cfg");
        return false;
    }
    fwrite(buf, 1, len, out_f);
    fclose(out_f);
    free(buf);

    if (cal->ls_center_x != 0 || cal->ls_center_y != 0 ||
        cal->rs_center_x != 0 || cal->rs_center_y != 0) {
        snprintf(note, note_sz,
                 "Updated woof.cfg (%d keys, trig=%d%% hyst=%d%%). Center offset in %s",
                 updated, trig_val, hyst_val, g_cal_path);
    } else {
        snprintf(note, note_sz, "Updated woof.cfg (%d keys, trig=%d%% hyst=%d%%)",
                 updated, trig_val, hyst_val);
    }
    return true;
}

static void draw_rect_fill(SDL_Renderer *r, float x, float y, float w, float h,
                           Uint8 cr, Uint8 cg, Uint8 cb, Uint8 ca)
{
    SDL_SetRenderDrawColor(r, cr, cg, cb, ca);
    SDL_FRect rc = {x, y, w, h};
    SDL_RenderFillRect(r, &rc);
}

static void draw_rect_outline(SDL_Renderer *r, float x, float y, float w, float h,
                              Uint8 cr, Uint8 cg, Uint8 cb, Uint8 ca)
{
    SDL_SetRenderDrawColor(r, cr, cg, cb, ca);
    SDL_FRect rc = {x, y, w, h};
    SDL_RenderRect(r, &rc);
}

static void draw_circle(SDL_Renderer *r, float cx, float cy, float radius, int segs,
                        Uint8 cr, Uint8 cg, Uint8 cb, Uint8 ca)
{
    SDL_SetRenderDrawColor(r, cr, cg, cb, ca);
    float prev_x = cx + radius;
    float prev_y = cy;
    for (int i = 1; i <= segs; i++) {
        float ang = (2.0f * PI_F * i) / (float)segs;
        float nx = cx + cosf(ang) * radius;
        float ny = cy + sinf(ang) * radius;
        SDL_RenderLine(r, prev_x, prev_y, nx, ny);
        prev_x = nx;
        prev_y = ny;
    }
}

static void draw_circle_filled(SDL_Renderer *r, float cx, float cy, float radius,
                               Uint8 cr, Uint8 cg, Uint8 cb, Uint8 ca)
{
    SDL_SetRenderDrawColor(r, cr, cg, cb, ca);
    int ir = (int)ceilf(radius);
    for (int dy = -ir; dy <= ir; dy++) {
        float dx = sqrtf(radius * radius - (float)(dy * dy));
        if (dx >= 0.0f) {
            SDL_RenderLine(r, cx - dx, cy + (float)dy, cx + dx, cy + (float)dy);
        }
    }
}

static void update_trigger(TriggerState *st, int raw_val, int press_pct, int hyst_pct)
{
    float pct = (raw_val / 32767.0f) * 100.0f;
    if (pct < 0.0f) pct = 0.0f;
    if (pct > 100.0f) pct = 100.0f;

    if (raw_val > st->peak_raw) st->peak_raw = raw_val;
    if (pct > st->peak_pct) st->peak_pct = pct;

    int release_pct = press_pct - hyst_pct;
    if (release_pct < 0) release_pct = 0;

    st->prev_active = st->active;
    if (!st->active && pct > (float)press_pct) {
        st->active = true;
        st->fire_count++;
    } else if (st->active && pct <= (float)release_pct) {
        st->active = false;
    }
}

static void update_stick(StickState *st, int raw_x, int raw_y,
                         int center_x, int center_y, int inner_pct, int outer_pct)
{
    st->raw_x = raw_x;
    st->raw_y = raw_y;

    float nx = (float)(raw_x - center_x) / 32767.0f;
    float ny = (float)(raw_y - center_y) / 32767.0f;
    float mag = sqrtf(nx * nx + ny * ny);
    if (mag > 1.0f) {
        nx /= mag;
        ny /= mag;
    }
    st->norm_x = nx;
    st->norm_y = ny;
    st->mag = mag;
    if (mag > st->peak_mag) st->peak_mag = mag;

    float inner = inner_pct / 100.0f;
    float outer = 1.0f - (outer_pct / 100.0f);
    if (mag <= inner) st->state = 0;
    else if (mag >= outer) st->state = 2;
    else st->state = 1;
}

static void draw_stick_panel(SDL_Renderer *r, float x, float y, float w, float h,
                             const char *title, const StickState *st,
                             int inner_pct, int outer_pct, int cx_off, int cy_off,
                             bool selected_inner, bool selected_outer)
{
    draw_rect_fill(r, x, y, w, h, 26, 30, 38, 255);
    if (selected_inner || selected_outer) {
        draw_rect_outline(r, x, y, w, h, 85, 195, 255, 255);
    } else {
        draw_rect_outline(r, x, y, w, h, 52, 60, 76, 255);
    }

    SDL_SetRenderDrawColor(r, 225, 232, 245, 255);
    SDL_RenderDebugTextFormat(r, x + 12, y + 10, "%s", title);

    const char *status_txt = (st->state == 2) ? "OUTER" : (st->state == 1 ? "ACTIVE" : "IDLE");
    Uint8 sr = (st->state == 2) ? 255 : (st->state == 1 ? 80 : 120);
    Uint8 sg = (st->state == 2) ? 210 : (st->state == 1 ? 225 : 135);
    Uint8 sb = (st->state == 2) ? 60 : (st->state == 1 ? 120 : 155);
    draw_rect_fill(r, x + w - 76, y + 6, 66, 16, sr / 3, sg / 3, sb / 3, 255);
    draw_rect_outline(r, x + w - 76, y + 6, 66, 16, sr, sg, sb, 255);
    SDL_SetRenderDrawColor(r, sr, sg, sb, 255);
    SDL_RenderDebugTextFormat(r, x + w - 68, y + 10, "%s", status_txt);

    float rad = 64.0f;
    float cx = x + 92.0f;
    float cy = y + 102.0f;

    /* Background disc */
    draw_circle_filled(r, cx, cy, rad, 18, 21, 28, 255);
    draw_circle(r, cx, cy, rad, 48, 70, 82, 102, 255);

    /* Outer deadzone ring */
    float outer_r = rad * (1.0f - outer_pct / 100.0f);
    draw_circle(r, cx, cy, outer_r, 48,
                selected_outer ? 255 : 190,
                selected_outer ? 215 : 145,
                selected_outer ? 70 : 50, 255);

    /* Peak magnitude ring */
    float peak_r = rad * (st->peak_mag > 1.0f ? 1.0f : st->peak_mag);
    if (peak_r > 2.0f) {
        draw_circle(r, cx, cy, peak_r, 40, 75, 110, 145, 255);
    }

    /* Inner deadzone circle */
    float inner_r = rad * (inner_pct / 100.0f);
    if (st->state == 0) {
        draw_circle_filled(r, cx, cy, inner_r, 42, 48, 60, 255);
    }
    draw_circle(r, cx, cy, inner_r, 36,
                selected_inner ? 255 : 220,
                selected_inner ? 120 : 90,
                selected_inner ? 120 : 90, 255);

    /* Crosshair */
    SDL_SetRenderDrawColor(r, 55, 65, 82, 255);
    SDL_RenderLine(r, cx - rad, cy, cx + rad, cy);
    SDL_RenderLine(r, cx, cy - rad, cx, cy + rad);

    /* Raw uncentered dot (faint purple) if center offset is set */
    if (cx_off != 0 || cy_off != 0) {
        float rx = cx + (st->raw_x / 32767.0f) * rad;
        float ry = cy + (st->raw_y / 32767.0f) * rad;
        draw_circle(r, rx, ry, 4.0f, 12, 165, 115, 235, 255);
    }

    /* Live vector & dot */
    float dx = cx + st->norm_x * rad;
    float dy = cy + st->norm_y * rad;
    SDL_SetRenderDrawColor(r, sr, sg, sb, 255);
    SDL_RenderLine(r, cx, cy, dx, dy);
    draw_circle_filled(r, dx, dy, 5.5f, sr, sg, sb, 255);

    /* Readouts to the right */
    float tx = x + 178.0f;
    float ty = y + 38.0f;
    SDL_SetRenderDrawColor(r, 175, 188, 210, 255);
    SDL_RenderDebugTextFormat(r, tx, ty,      "Raw X/Y : %6d / %6d", st->raw_x, st->raw_y);
    SDL_RenderDebugTextFormat(r, tx, ty + 18, "Center  : %6d / %6d", cx_off, cy_off);
    SDL_SetRenderDrawColor(r, sr, sg, sb, 255);
    SDL_RenderDebugTextFormat(r, tx, ty + 40, "Mag     : %5.1f%%", st->mag * 100.0f);
    SDL_SetRenderDrawColor(r, 145, 175, 215, 255);
    SDL_RenderDebugTextFormat(r, tx, ty + 58, "Peak    : %5.1f%%", st->peak_mag * 100.0f);
    SDL_SetRenderDrawColor(r, selected_inner ? 255 : 220, selected_inner ? 130 : 120, 120, 255);
    SDL_RenderDebugTextFormat(r, tx, ty + 80, "Inner DZ: %2d%%  (red)", inner_pct);
    SDL_SetRenderDrawColor(r, selected_outer ? 255 : 210, selected_outer ? 225 : 170, 80, 255);
    SDL_RenderDebugTextFormat(r, tx, ty + 98, "Outer DZ: %2d%%  (amber)", outer_pct);
    SDL_SetRenderDrawColor(r, 120, 132, 152, 255);
    SDL_RenderDebugText(r, tx, ty + 120, "Press C to zero center");
}

static void draw_trigger_panel(SDL_Renderer *r, float x, float y, float w, float h,
                               const char *title, int raw_val, const TriggerState *st,
                               int light_pct, int press_pct, int hyst_pct,
                               bool selected_light, bool selected_press, bool selected_hyst)
{
    int release_pct = press_pct - hyst_pct;
    if (release_pct < 0) release_pct = 0;

    float pct = (raw_val / 32767.0f) * 100.0f;
    if (pct < 0.0f) pct = 0.0f;
    if (pct > 100.0f) pct = 100.0f;

    bool in_hyst = st->active && pct <= (float)press_pct && pct > (float)release_pct;

    draw_rect_fill(r, x, y, w, h, 26, 30, 38, 255);
    if (selected_light || selected_press || selected_hyst) {
        draw_rect_outline(r, x, y, w, h, 85, 195, 255, 255);
    } else {
        draw_rect_outline(r, x, y, w, h, 52, 60, 76, 255);
    }

    SDL_SetRenderDrawColor(r, 225, 232, 245, 255);
    SDL_RenderDebugTextFormat(r, x + 12, y + 10, "%s", title);

    const char *badge = st->active ? (in_hyst ? "HOLD (HYST)" : "ACTIVE / FIRE") : "IDLE";
    Uint8 br = st->active ? (in_hyst ? 255 : 255) : 125;
    Uint8 bg = st->active ? (in_hyst ? 200 : 85) : 140;
    Uint8 bb = st->active ? (in_hyst ? 55 : 70) : 160;
    draw_rect_fill(r, x + w - 126, y + 6, 114, 16, br / 3, bg / 3, bb / 3, 255);
    draw_rect_outline(r, x + w - 126, y + 6, 114, 16, br, bg, bb, 255);
    SDL_SetRenderDrawColor(r, br, bg, bb, 255);
    SDL_RenderDebugTextFormat(r, x + w - 118, y + 10, "%s", badge);

    /* Gauge bar */
    float bx = x + 14.0f;
    float by = y + 36.0f;
    float bw = w - 28.0f;
    float bh = 36.0f;

    draw_rect_fill(r, bx, by, bw, bh, 16, 19, 25, 255);

    /* Shaded hysteresis band (release .. press) */
    if (hyst_pct > 0 && release_pct < press_pct) {
        float hx1 = bx + bw * (release_pct / 100.0f);
        float hx2 = bx + bw * (press_pct / 100.0f);
        draw_rect_fill(r, hx1, by, hx2 - hx1, bh, 85, 70, 28, 255);
    }

    /* Live fill */
    float fw = bw * (pct / 100.0f);
    if (fw > 0.0f) {
        if (st->active) {
            draw_rect_fill(r, bx, by, fw, bh, in_hyst ? 235 : 240, in_hyst ? 180 : 75, 55, 255);
        } else {
            draw_rect_fill(r, bx, by, fw, bh, 70, 165, 115, 255);
        }
    }

    /* 10% ticks */
    SDL_SetRenderDrawColor(r, 55, 63, 78, 255);
    for (int t = 10; t <= 90; t += 10) {
        float tx = bx + bw * (t / 100.0f);
        SDL_RenderLine(r, tx, by + bh - 6, tx, by + bh);
    }

    /* Peak marker */
    if (st->peak_pct > 0.5f) {
        float px = bx + bw * (st->peak_pct / 100.0f);
        SDL_SetRenderDrawColor(r, 120, 200, 255, 255);
        SDL_RenderLine(r, px, by - 3, px, by + bh + 3);
    }

    /* Light stage threshold line (if enabled and below full threshold) */
    if (light_pct > 0 && light_pct < press_pct) {
        float lx = bx + bw * (light_pct / 100.0f);
        SDL_SetRenderDrawColor(r, selected_light ? 120 : 80, 240, selected_light ? 190 : 145, 255);
        SDL_RenderLine(r, lx, by - 5, lx, by + bh + 5);
        SDL_RenderLine(r, lx + 1, by - 5, lx + 1, by + bh + 5);
    }

    /* Release threshold line */
    if (hyst_pct > 0) {
        float rx = bx + bw * (release_pct / 100.0f);
        SDL_SetRenderDrawColor(r, selected_hyst ? 255 : 230, selected_hyst ? 235 : 195, 75, 255);
        SDL_RenderLine(r, rx, by - 4, rx, by + bh + 4);
    }

    /* Press threshold line (2px thick) */
    float tx = bx + bw * (press_pct / 100.0f);
    SDL_SetRenderDrawColor(r, selected_press ? 105 : 245, selected_press ? 230 : 250, 255, 255);
    SDL_RenderLine(r, tx, by - 5, tx, by + bh + 5);
    SDL_RenderLine(r, tx + 1, by - 5, tx + 1, by + bh + 5);

    draw_rect_outline(r, bx, by, bw, bh, 70, 80, 98, 255);

    /* Numeric readouts */
    SDL_SetRenderDrawColor(r, 205, 214, 232, 255);
    SDL_RenderDebugTextFormat(r, bx, by + 44,
                              "Value: %5.1f%% (%5d/32767)   Peak: %5.1f%%   Fires: %d",
                              pct, raw_val, st->peak_pct, st->fire_count);
    SDL_SetRenderDrawColor(r, 150, 210, 255, 255);
    SDL_RenderDebugTextFormat(r, bx, by + 62,
                              "Press > %2d%%   Release <= %2d%%   (Hyst band: %2d%%)",
                              press_pct, release_pct, hyst_pct);
}

static void draw_button_badge(SDL_Renderer *r, float x, float y, float w, float h,
                              const char *label, bool pressed)
{
    if (pressed) {
        draw_rect_fill(r, x, y, w, h, 45, 195, 120, 255);
        draw_rect_outline(r, x, y, w, h, 145, 255, 195, 255);
        SDL_SetRenderDrawColor(r, 10, 24, 18, 255);
    } else {
        draw_rect_fill(r, x, y, w, h, 36, 42, 54, 255);
        draw_rect_outline(r, x, y, w, h, 68, 78, 96, 255);
        SDL_SetRenderDrawColor(r, 190, 200, 218, 255);
    }
    float tx = x + (w - (float)strlen(label) * 8.0f) * 0.5f;
    float ty = y + (h - 8.0f) * 0.5f;
    SDL_RenderDebugText(r, tx, ty, label);
}

static void wizard_snapshot(MapWizard *wiz, SDL_Joystick *joy)
{
    memset(wiz->base_axes, 0, sizeof(wiz->base_axes));
    memset(wiz->base_btns, 0, sizeof(wiz->base_btns));
    memset(wiz->base_hats, 0, sizeof(wiz->base_hats));
    if (!joy) return;

    int na = SDL_GetNumJoystickAxes(joy);
    int nb = SDL_GetNumJoystickButtons(joy);
    int nh = SDL_GetNumJoystickHats(joy);
    for (int i = 0; i < na && i < 16; i++) wiz->base_axes[i] = SDL_GetJoystickAxis(joy, i);
    for (int i = 0; i < nb && i < 32; i++) wiz->base_btns[i] = SDL_GetJoystickButton(joy, i);
    for (int i = 0; i < nh && i < 4; i++) wiz->base_hats[i] = SDL_GetJoystickHat(joy, i);
}

static bool wizard_controls_neutral(const MapWizard *wiz, SDL_Joystick *joy)
{
    if (!joy) return true;
    int nb = SDL_GetNumJoystickButtons(joy);
    int nh = SDL_GetNumJoystickHats(joy);
    int na = SDL_GetNumJoystickAxes(joy);
    for (int i = 0; i < nb && i < 32; i++) {
        if (SDL_GetJoystickButton(joy, i)) return false;
    }
    for (int i = 0; i < nh && i < 4; i++) {
        if (SDL_GetJoystickHat(joy, i) != 0) return false;
    }
    for (int i = 0; i < na && i < 16; i++) {
        if (abs(SDL_GetJoystickAxis(joy, i) - wiz->base_axes[i]) > 9000) return false;
    }
    return true;
}

static void wizard_start(MapWizard *wiz, SDL_Joystick *joy)
{
    memset(wiz, 0, sizeof(*wiz));
    wiz->active = true;
    wiz->step = 0;
    wiz->waiting_release = false;
    wizard_snapshot(wiz, joy);
    snprintf(wiz->last_captured, sizeof(wiz->last_captured),
             "Follow each prompt. Backspace=Skip, Esc=Cancel");
}

static bool wizard_axis_used(const MapWizard *wiz, int step_limit, int axis_idx)
{
    char prefix[16];
    snprintf(prefix, sizeof(prefix), "a%d", axis_idx);
    size_t plen = strlen(prefix);
    for (int i = 0; i < step_limit; i++) {
        const char *tok = wiz->tokens[i];
        if (strncmp(tok, prefix, plen) == 0 && (tok[plen] == '\0' || tok[plen] == '~')) {
            return true;
        }
    }
    return false;
}

static void wizard_finish(MapWizard *wiz, Calibration *cal, SDL_JoystickID active_id,
                          SDL_Gamepad **pad_out)
{
    char built[512];
    size_t pos = 0;
    int written = snprintf(built, sizeof(built), "%s,%s,", cal->guid, cal->name);
    if (written > 0 && (size_t)written < sizeof(built)) pos = (size_t)written;

    for (int i = 0; i < NUM_MAP_STEPS; i++) {
        if (wiz->tokens[i][0] == '\0') continue;
        int n = snprintf(built + pos, sizeof(built) - pos, "%s:%s,",
                         kMapSteps[i].sdl_key, wiz->tokens[i]);
        if (n > 0 && pos + (size_t)n < sizeof(built)) pos += (size_t)n;
    }
    snprintf(built + pos, sizeof(built) - pos, "platform:macOS,");

    snprintf(cal->mapping, sizeof(cal->mapping), "%s", built);
    SDL_AddGamepadMapping(cal->mapping);

    if (*pad_out) {
        SDL_CloseGamepad(*pad_out);
        *pad_out = NULL;
    }
    if (active_id != 0 && SDL_IsGamepad(active_id)) {
        *pad_out = SDL_OpenGamepad(active_id);
    }

    wiz->active = false;
    set_toast("Mapping learned & applied! Test live, then press S or W to save.", 5000);
}

static void wizard_update(MapWizard *wiz, Calibration *cal, SDL_Joystick *joy,
                          SDL_JoystickID active_id, SDL_Gamepad **pad_out)
{
    if (!wiz->active || !joy) return;

    if (wiz->waiting_release) {
        if (wizard_controls_neutral(wiz, joy)) {
            wiz->waiting_release = false;
            wizard_snapshot(wiz, joy);
        }
        return;
    }

    const MapStep *ms = &kMapSteps[wiz->step];
    int nb = SDL_GetNumJoystickButtons(joy);
    int nh = SDL_GetNumJoystickHats(joy);
    int na = SDL_GetNumJoystickAxes(joy);
    bool captured = false;

    if (ms->kind == MAP_BUTTON || ms->kind == MAP_DPAD) {
        for (int i = 0; i < nb && i < 32; i++) {
            bool cur = SDL_GetJoystickButton(joy, i);
            if (cur && !wiz->base_btns[i]) {
                snprintf(wiz->tokens[wiz->step], sizeof(wiz->tokens[wiz->step]), "b%d", i);
                captured = true;
                break;
            }
        }
        if (!captured && ms->kind == MAP_DPAD) {
            for (int h = 0; h < nh && h < 4; h++) {
                Uint8 hv = SDL_GetJoystickHat(joy, h);
                if (hv != 0 && hv != wiz->base_hats[h]) {
                    /* Keep only single cardinal bit if possible */
                    Uint8 bit = (hv & 0x01) ? 1 : (hv & 0x02) ? 2 : (hv & 0x04) ? 4 : (hv & 0x08) ? 8 : hv;
                    snprintf(wiz->tokens[wiz->step], sizeof(wiz->tokens[wiz->step]), "h%d.%d", h, bit);
                    captured = true;
                    break;
                }
            }
        }
    } else if (ms->kind == MAP_TRIGGER) {
        int best_axis = -1;
        int best_delta = 0;
        for (int i = 0; i < na && i < 16; i++) {
            if (wizard_axis_used(wiz, wiz->step, i)) continue;
            int v = SDL_GetJoystickAxis(joy, i);
            int d = v - wiz->base_axes[i];
            if (d > 12000 && d > best_delta) {
                best_delta = d;
                best_axis = i;
            }
        }
        if (best_axis >= 0) {
            snprintf(wiz->tokens[wiz->step], sizeof(wiz->tokens[wiz->step]), "a%d", best_axis);
            captured = true;
        } else {
            for (int i = 0; i < nb && i < 32; i++) {
                if (SDL_GetJoystickButton(joy, i) && !wiz->base_btns[i]) {
                    snprintf(wiz->tokens[wiz->step], sizeof(wiz->tokens[wiz->step]), "b%d", i);
                    captured = true;
                    break;
                }
            }
        }
    } else if (ms->kind == MAP_STICK_AXIS) {
        int best_axis = -1;
        int best_abs = 0;
        int best_delta = 0;
        for (int i = 0; i < na && i < 16; i++) {
            if (wizard_axis_used(wiz, wiz->step, i)) continue;
            int v = SDL_GetJoystickAxis(joy, i);
            int d = v - wiz->base_axes[i];
            int ad = abs(d);
            if (ad > 14000 && ad > best_abs) {
                best_abs = ad;
                best_delta = d;
                best_axis = i;
            }
        }
        if (best_axis >= 0) {
            snprintf(wiz->tokens[wiz->step], sizeof(wiz->tokens[wiz->step]),
                     "a%d%s", best_axis, (best_delta < 0) ? "~" : "");
            captured = true;
        }
    }

    if (captured) {
        snprintf(wiz->last_captured, sizeof(wiz->last_captured),
                 "Captured %s = %s", ms->sdl_key, wiz->tokens[wiz->step]);
        wiz->step++;
        if (wiz->step >= NUM_MAP_STEPS) {
            wizard_finish(wiz, cal, active_id, pad_out);
        } else {
            wiz->waiting_release = true;
        }
    }
}

static void draw_wizard_overlay(SDL_Renderer *r, const MapWizard *wiz)
{
    if (!wiz->active) return;

    float ow = 680.0f;
    float oh = 240.0f;
    float ox = (WIN_W - ow) * 0.5f;
    float oy = (WIN_H - oh) * 0.5f;

    /* Subtle dark dim backdrop */
    SDL_SetRenderDrawBlendMode(r, SDL_BLENDMODE_BLEND);
    draw_rect_fill(r, 0, 0, WIN_W, WIN_H, 0, 0, 0, 175);
    SDL_SetRenderDrawBlendMode(r, SDL_BLENDMODE_NONE);

    draw_rect_fill(r, ox, oy, ow, oh, 24, 30, 42, 255);
    draw_rect_outline(r, ox, oy, ow, oh, 95, 205, 255, 255);
    draw_rect_outline(r, ox + 1, oy + 1, ow - 2, oh - 2, 95, 205, 255, 255);

    /* Progress bar */
    float px = ox + 28.0f, py = oy + 52.0f, pw = ow - 56.0f, ph = 12.0f;
    draw_rect_fill(r, px, py, pw, ph, 14, 18, 25, 255);
    draw_rect_fill(r, px, py, pw * ((float)wiz->step / (float)NUM_MAP_STEPS), ph,
                   85, 205, 145, 255);
    draw_rect_outline(r, px, py, pw, ph, 65, 80, 102, 255);

    SDL_SetRenderDrawColor(r, 125, 215, 255, 255);
    SDL_RenderDebugTextFormat(r, ox + 28, oy + 24,
                              "GUIDED MAPPING WIZARD   [Step %d / %d]",
                              wiz->step + 1, NUM_MAP_STEPS);

    const MapStep *ms = &kMapSteps[wiz->step];
    if (wiz->waiting_release) {
        SDL_SetRenderDrawColor(r, 255, 215, 85, 255);
        SDL_RenderDebugText(r, ox + 28, oy + 96, "Release all buttons / sticks / triggers...");
    } else {
        SDL_SetRenderDrawColor(r, 255, 255, 255, 255);
        SDL_RenderDebugTextFormat(r, ox + 28, oy + 92, ">>>  %s", ms->prompt);
        SDL_SetRenderDrawColor(r, 165, 185, 210, 255);
        SDL_RenderDebugTextFormat(r, ox + 28, oy + 120, "(%s  ->  SDL key: %s)",
                                  ms->hint, ms->sdl_key);
    }

    SDL_SetRenderDrawColor(r, 115, 235, 165, 255);
    SDL_RenderDebugTextFormat(r, ox + 28, oy + 162, "%s", wiz->last_captured);

    SDL_SetRenderDrawColor(r, 145, 160, 185, 255);
    SDL_RenderDebugText(r, ox + 28, oy + 202,
                        "[Backspace] Skip optional button    [Esc] Cancel & keep previous mapping");
}

static void adjust_selection(Calibration *cal, int sel, int delta)
{
    switch (sel) {
        case SEL_LT_PRESS: cal->lt_press_pct = clamp_int(cal->lt_press_pct + delta, 0, 95); break;
        case SEL_LT_HYST:  cal->lt_hyst_pct  = clamp_int(cal->lt_hyst_pct + delta, 0, 25);  break;
        case SEL_RT_LIGHT: cal->rt_light_pct = clamp_int(cal->rt_light_pct + delta, 0, 90); break;
        case SEL_RT_PRESS: cal->rt_press_pct = clamp_int(cal->rt_press_pct + delta, 0, 95); break;
        case SEL_RT_HYST:  cal->rt_hyst_pct  = clamp_int(cal->rt_hyst_pct + delta, 0, 25);  break;
        case SEL_LS_INNER: cal->ls_inner_pct = clamp_int(cal->ls_inner_pct + delta, 0, 50); break;
        case SEL_LS_OUTER: cal->ls_outer_pct = clamp_int(cal->ls_outer_pct + delta, 0, 30); break;
        case SEL_RS_INNER: cal->rs_inner_pct = clamp_int(cal->rs_inner_pct + delta, 0, 50); break;
        case SEL_RS_OUTER: cal->rs_outer_pct = clamp_int(cal->rs_outer_pct + delta, 0, 30); break;
    }
}

int main(int argc, char **argv)
{
    if (argc > 1) g_cal_path = argv[1];

    const char *home = getenv("HOME");
    if (home) {
        snprintf(g_woof_cfg_path, sizeof(g_woof_cfg_path),
                 "%s/Library/Application Support/woof/woof.cfg", home);
    }

    Calibration cal;
    init_defaults(&cal);
    bool loaded_cal = load_calibration(&cal, g_cal_path);
    if (!loaded_cal) {
        load_woof_defaults(&cal);
    }

    /* Default to IOKit HID unless user explicitly overrode SDL_JOYSTICK_MFI */
    if (!getenv("SDL_JOYSTICK_MFI")) {
        SDL_SetHint(SDL_HINT_JOYSTICK_MFI, "0");
    }
    SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1");
    SDL_AddGamepadMapping(DEFAULT_MAPPING);
    if (cal.mapping[0]) {
        SDL_AddGamepadMapping(cal.mapping);
    }

    if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD | SDL_INIT_JOYSTICK | SDL_INIT_EVENTS)) {
        fprintf(stderr, "SDL_Init failed: %s\n", SDL_GetError());
        return 1;
    }

    SDL_Window *win = SDL_CreateWindow("Doom Controller Calibrator (SDL3)",
                                       WIN_W, WIN_H,
                                       SDL_WINDOW_HIGH_PIXEL_DENSITY);
    if (!win) {
        fprintf(stderr, "SDL_CreateWindow failed: %s\n", SDL_GetError());
        SDL_Quit();
        return 1;
    }
    SDL_Renderer *ren = SDL_CreateRenderer(win, NULL);
    if (!ren) {
        fprintf(stderr, "SDL_CreateRenderer failed: %s\n", SDL_GetError());
        SDL_DestroyWindow(win);
        SDL_Quit();
        return 1;
    }
    SDL_SetRenderLogicalPresentation(ren, WIN_W, WIN_H, SDL_LOGICAL_PRESENTATION_LETTERBOX);

    SDL_JoystickID active_id = 0;
    SDL_Joystick *joy = NULL;
    SDL_Gamepad *pad = NULL;

    TriggerState lt_st = {0}, rt_st = {0};
    StickState ls_st = {0}, rs_st = {0};
    MapWizard wiz = {0};
    int selected = SEL_RT_PRESS;

    if (loaded_cal) {
        char msg[200];
        snprintf(msg, sizeof(msg), "Loaded %s", g_cal_path);
        set_toast(msg, 3000);
    }

    bool running = true;
    while (running) {
        SDL_Event ev;
        while (SDL_PollEvent(&ev)) {
            if (ev.type == SDL_EVENT_QUIT) {
                running = false;
            } else if (ev.type == SDL_EVENT_KEY_DOWN) {
                SDL_Keycode k = ev.key.key;
                bool shift = (ev.key.mod & SDL_KMOD_SHIFT) != 0;
                int step = shift ? 1 : 5;

                if (wiz.active) {
                    if (k == SDLK_ESCAPE) {
                        wiz.active = false;
                        set_toast("Mapping wizard cancelled", 2500);
                    } else if (k == SDLK_BACKSPACE || k == SDLK_DELETE) {
                        wiz.tokens[wiz.step][0] = '\0';
                        snprintf(wiz.last_captured, sizeof(wiz.last_captured),
                                 "Skipped %s", kMapSteps[wiz.step].sdl_key);
                        wiz.step++;
                        if (wiz.step >= NUM_MAP_STEPS) {
                            wizard_finish(&wiz, &cal, active_id, &pad);
                        } else {
                            wiz.waiting_release = false;
                            wizard_snapshot(&wiz, joy);
                        }
                    }
                    continue;
                }

                if (k == SDLK_ESCAPE || k == SDLK_Q) {
                    running = false;
                } else if (k == SDLK_M) {
                    if (joy) {
                        wizard_start(&wiz, joy);
                    } else {
                        set_toast("Connect a controller first to run mapping wizard", 2500);
                    }
                } else if (k == SDLK_DOWN || (k == SDLK_TAB && !shift)) {
                    selected = (selected + 1) % NUM_SELECTIONS;
                } else if (k == SDLK_UP || (k == SDLK_TAB && shift)) {
                    selected = (selected + NUM_SELECTIONS - 1) % NUM_SELECTIONS;
                } else if (k == SDLK_RIGHT || k == SDLK_EQUALS || k == SDLK_KP_PLUS) {
                    adjust_selection(&cal, selected, step);
                } else if (k == SDLK_LEFT || k == SDLK_MINUS || k == SDLK_KP_MINUS) {
                    adjust_selection(&cal, selected, -step);
                } else if (k == SDLK_R) {
                    lt_st.fire_count = 0; lt_st.peak_raw = 0; lt_st.peak_pct = 0.0f;
                    rt_st.fire_count = 0; rt_st.peak_raw = 0; rt_st.peak_pct = 0.0f;
                    ls_st.peak_mag = 0.0f;
                    rs_st.peak_mag = 0.0f;
                    set_toast("Reset peaks and trigger fire counters", 2000);
                } else if (k == SDLK_C) {
                    if (pad) {
                        cal.ls_center_x = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFTX);
                        cal.ls_center_y = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFTY);
                        cal.rs_center_x = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_RIGHTX);
                        cal.rs_center_y = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_RIGHTY);
                        ls_st.peak_mag = 0.0f;
                        rs_st.peak_mag = 0.0f;
                        char msg[200];
                        snprintf(msg, sizeof(msg),
                                 "Captured center: LS(%d,%d) RS(%d,%d)",
                                 cal.ls_center_x, cal.ls_center_y,
                                 cal.rs_center_x, cal.rs_center_y);
                        set_toast(msg, 3000);
                    } else {
                        set_toast("No gamepad connected to capture center", 2000);
                    }
                } else if (k == SDLK_0) {
                    cal.ls_center_x = cal.ls_center_y = 0;
                    cal.rs_center_x = cal.rs_center_y = 0;
                    set_toast("Cleared stick center offsets", 2000);
                } else if (k == SDLK_S) {
                    if (save_calibration(&cal, g_cal_path)) {
                        char msg[200];
                        snprintf(msg, sizeof(msg), "Saved profile to %s", g_cal_path);
                        set_toast(msg, 3000);
                    } else {
                        set_toast("ERROR: Could not write calibration file", 3500);
                    }
                } else if (k == SDLK_W) {
                    save_calibration(&cal, g_cal_path);
                    char note[220];
                    save_to_woof_cfg(&cal, note, sizeof(note));
                    set_toast(note, 4500);
                }
            } else if (ev.type == SDL_EVENT_JOYSTICK_REMOVED) {
                if (ev.jdevice.which == active_id) {
                    if (pad) { SDL_CloseGamepad(pad); pad = NULL; }
                    if (joy) { SDL_CloseJoystick(joy); joy = NULL; }
                    active_id = 0;
                }
            }
        }

        /* Auto-connect first available controller */
        if (!joy) {
            int count = 0;
            SDL_JoystickID *ids = SDL_GetJoysticks(&count);
            if (count > 0) {
                active_id = ids[0];
                joy = SDL_OpenJoystick(active_id);
                if (SDL_IsGamepad(active_id)) {
                    pad = SDL_OpenGamepad(active_id);
                }
                const char *nm = SDL_GetJoystickNameForID(active_id);
                snprintf(cal.name, sizeof(cal.name), "%s", nm ? nm : "Unknown");
                SDL_GUID g = SDL_GetJoystickGUIDForID(active_id);
                SDL_GUIDToString(g, cal.guid, sizeof(cal.guid));
                snprintf(cal.vidpid, sizeof(cal.vidpid), "0x%04X:0x%04X",
                         SDL_GetJoystickVendorForID(active_id),
                         SDL_GetJoystickProductForID(active_id));
                if (pad) {
                    char *m = SDL_GetGamepadMapping(pad);
                    if (m) {
                        snprintf(cal.mapping, sizeof(cal.mapping), "%s", m);
                        SDL_free(m);
                    }
                }
            }
            if (ids) SDL_free(ids);
        }

        /* Update wizard or live states */
        int lt_raw = 0, rt_raw = 0;
        if (wiz.active) {
            wizard_update(&wiz, &cal, joy, active_id, &pad);
        }
        if (pad) {
            lt_raw = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFT_TRIGGER);
            rt_raw = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_RIGHT_TRIGGER);
            update_trigger(&lt_st, lt_raw, cal.lt_press_pct, cal.lt_hyst_pct);
            update_trigger(&rt_st, rt_raw, cal.rt_press_pct, cal.rt_hyst_pct);

            update_stick(&ls_st,
                         SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFTX),
                         SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFTY),
                         cal.ls_center_x, cal.ls_center_y,
                         cal.ls_inner_pct, cal.ls_outer_pct);
            update_stick(&rs_st,
                         SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_RIGHTX),
                         SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_RIGHTY),
                         cal.rs_center_x, cal.rs_center_y,
                         cal.rs_inner_pct, cal.rs_outer_pct);
        }

        /* Background */
        SDL_SetRenderDrawColor(ren, 17, 20, 26, 255);
        SDL_RenderClear(ren);

        /* Header */
        draw_rect_fill(ren, 16, 12, WIN_W - 32, 54, 24, 28, 36, 255);
        draw_rect_outline(ren, 16, 12, WIN_W - 32, 54, 52, 60, 76, 255);
        if (joy) {
            SDL_SetRenderDrawColor(ren, 110, 235, 165, 255);
            SDL_RenderDebugTextFormat(ren, 28, 22,
                                      "CONNECTED: %s  (%s)  GUID: %s  [%s]",
                                      cal.name, cal.vidpid, cal.guid,
                                      pad ? "MAPPED SDL_Gamepad" : "RAW Joystick");
        } else {
            SDL_SetRenderDrawColor(ren, 255, 185, 85, 255);
            SDL_RenderDebugText(ren, 28, 22,
                                "WAITING FOR CONTROLLER... Press a button on your ASUS Gamepad to wake/connect.");
        }
        const char *mfi = getenv("SDL_JOYSTICK_MFI");
        SDL_SetRenderDrawColor(ren, 145, 160, 185, 255);
        SDL_RenderDebugTextFormat(ren, 28, 42,
                                  "Backend: %s  |  [M] Learn Mapping   [Arrows] Adjust (Shift=1%%)   [C] Center   [R] Reset   [S] Save   [W] Woof   [Q] Quit",
                                  (mfi && strcmp(mfi, "1") == 0) ? "MFi" : "IOKit HID");

        /* Analog sticks row */
        draw_stick_panel(ren, 16, 78, 536, 198, "LEFT STICK (Move / Strafe)",
                         &ls_st, cal.ls_inner_pct, cal.ls_outer_pct,
                         cal.ls_center_x, cal.ls_center_y,
                         selected == SEL_LS_INNER, selected == SEL_LS_OUTER);
        draw_stick_panel(ren, 568, 78, 536, 198, "RIGHT STICK (Turn / Look)",
                         &rs_st, cal.rs_inner_pct, cal.rs_outer_pct,
                         cal.rs_center_x, cal.rs_center_y,
                         selected == SEL_RS_INNER, selected == SEL_RS_OUTER);

        /* Triggers row */
        draw_trigger_panel(ren, 16, 288, 536, 120, "LEFT TRIGGER (LT / L2)",
                           lt_raw, &lt_st, 0, cal.lt_press_pct, cal.lt_hyst_pct,
                           false, selected == SEL_LT_PRESS, selected == SEL_LT_HYST);
        draw_trigger_panel(ren, 568, 288, 536, 120, "RIGHT TRIGGER (RT / R2 - FIRE)",
                           rt_raw, &rt_st, cal.rt_light_pct, cal.rt_press_pct, cal.rt_hyst_pct,
                           selected == SEL_RT_LIGHT, selected == SEL_RT_PRESS, selected == SEL_RT_HYST);

        /* Digital Buttons + Raw Monitor */
        draw_rect_fill(ren, 16, 420, 536, 178, 26, 30, 38, 255);
        draw_rect_outline(ren, 16, 420, 536, 178, 52, 60, 76, 255);
        SDL_SetRenderDrawColor(ren, 225, 232, 245, 255);
        SDL_RenderDebugText(ren, 28, 430, "MAPPED GAMEPAD BUTTONS");

        if (pad) {
            /* Row 1: Shoulders & Stick clicks */
            draw_button_badge(ren, 28,  450, 74, 28, "LB", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_LEFT_SHOULDER));
            draw_button_badge(ren, 110, 450, 74, 28, "RB", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER));
            draw_button_badge(ren, 200, 450, 66, 28, "LS", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_LEFT_STICK));
            draw_button_badge(ren, 274, 450, 66, 28, "RS", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_RIGHT_STICK));
            draw_button_badge(ren, 356, 450, 56, 28, "BACK", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_BACK));
            draw_button_badge(ren, 418, 450, 58, 28, "HOME", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_GUIDE));
            draw_button_badge(ren, 482, 450, 58, 28, "STRT", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_START));

            /* Face buttons */
            draw_button_badge(ren, 404, 492, 50, 28, "Y", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_NORTH));
            draw_button_badge(ren, 348, 524, 50, 28, "X", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_WEST));
            draw_button_badge(ren, 460, 524, 50, 28, "B", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_EAST));
            draw_button_badge(ren, 404, 556, 50, 28, "A", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_SOUTH));

            /* D-pad */
            draw_button_badge(ren, 92,  492, 50, 28, "UP", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_DPAD_UP));
            draw_button_badge(ren, 36,  524, 50, 28, "LF", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_DPAD_LEFT));
            draw_button_badge(ren, 148, 524, 50, 28, "RT", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_DPAD_RIGHT));
            draw_button_badge(ren, 92,  556, 50, 28, "DN", SDL_GetGamepadButton(pad, SDL_GAMEPAD_BUTTON_DPAD_DOWN));

            /* Virtual trigger buttons */
            draw_button_badge(ren, 224, 504, 96, 30, "LT ACTIVE", lt_st.active);
            draw_button_badge(ren, 224, 542, 96, 30, "RT ACTIVE", rt_st.active);
        }

        /* Raw IOKit HID Activity Panel */
        draw_rect_fill(ren, 16, 610, 536, 136, 26, 30, 38, 255);
        draw_rect_outline(ren, 16, 610, 536, 136, 52, 60, 76, 255);
        SDL_SetRenderDrawColor(ren, 225, 232, 245, 255);
        SDL_RenderDebugText(ren, 28, 620, "RAW HID AXES / BUTTONS / HAT (verify mapping)");

        if (joy) {
            int na = SDL_GetNumJoystickAxes(joy);
            int nb = SDL_GetNumJoystickButtons(joy);
            int nh = SDL_GetNumJoystickHats(joy);

            float ax_y = 640.0f;
            for (int i = 0; i < na && i < 6; i++) {
                int v = SDL_GetJoystickAxis(joy, i);
                float col_x = 28.0f + (float)(i % 3) * 172.0f;
                float row_y = ax_y + (float)(i / 3) * 20.0f;
                SDL_SetRenderDrawColor(ren, abs(v) > 2000 ? 120 : 165, 200, 220, 255);
                SDL_RenderDebugTextFormat(ren, col_x, row_y, "a%d: %6d", i, v);
            }

            float bt_y = 686.0f;
            for (int i = 0; i < nb && i < 12; i++) {
                bool p = SDL_GetJoystickButton(joy, i);
                char bl[8];
                snprintf(bl, sizeof(bl), "b%d", i);
                draw_button_badge(ren, 28.0f + (float)i * 42.0f, bt_y, 38.0f, 24.0f, bl, p);
            }

            if (nh > 0) {
                Uint8 hv = SDL_GetJoystickHat(joy, 0);
                SDL_SetRenderDrawColor(ren, hv ? 110 : 155, hv ? 235 : 170, hv ? 165 : 190, 255);
                SDL_RenderDebugTextFormat(ren, 28, 722, "Hat h0: 0x%02X  (1=U 2=R 4=D 8=L)", hv);
            }
        }

        /* Interactive Threshold Controls Panel (right bottom) */
        draw_rect_fill(ren, 568, 420, 536, 326, 26, 30, 38, 255);
        draw_rect_outline(ren, 568, 420, 536, 326, 52, 60, 76, 255);
        SDL_SetRenderDrawColor(ren, 225, 232, 245, 255);
        SDL_RenderDebugText(ren, 582, 430, "THRESHOLDS  (Up/Down select, Left/Right adjust)");

        struct {
            const char *label;
            int value;
            int min_v;
            int max_v;
            const char *note;
        } rows[NUM_SELECTIONS] = {
            {"LT Press Threshold",     cal.lt_press_pct, 0, 95, "woof patch / shared"},
            {"LT Hysteresis Band",     cal.lt_hyst_pct,  0, 25, "release = press - band"},
            {"RT Light (1-shot/1bbl)", cal.rt_light_pct, 0, 90, "0=off, woof.cfg native"},
            {"RT Full (Auto/2-bbl)",   cal.rt_press_pct, 0, 95, "woof.cfg max=95%"},
            {"RT Hysteresis Band",     cal.rt_hyst_pct,  0, 25, "woof.cfg native"},
            {"Left Stick Inner DZ",    cal.ls_inner_pct, 0, 50, "woof.cfg native"},
            {"Left Stick Outer DZ",    cal.ls_outer_pct, 0, 30, "woof.cfg native"},
            {"Right Stick Inner DZ",   cal.rs_inner_pct, 0, 50, "woof.cfg native"},
            {"Right Stick Outer DZ",   cal.rs_outer_pct, 0, 30, "woof.cfg native"},
        };

        for (int i = 0; i < NUM_SELECTIONS; i++) {
            float ry = 450.0f + (float)i * 25.0f;
            bool sel = (i == selected);
            if (sel) {
                draw_rect_fill(ren, 578, ry - 4, 516, 24, 42, 68, 96, 255);
                draw_rect_outline(ren, 578, ry - 4, 516, 24, 85, 195, 255, 255);
                SDL_SetRenderDrawColor(ren, 255, 255, 255, 255);
            } else {
                SDL_SetRenderDrawColor(ren, 185, 195, 215, 255);
            }
            SDL_RenderDebugTextFormat(ren, 588, ry + 4, "%c %-22s %2d%%",
                                      sel ? '>' : ' ', rows[i].label, rows[i].value);

            /* Tiny inline bar */
            float ibx = 832.0f, ibw = 100.0f;
            draw_rect_fill(ren, ibx, ry + 3, ibw, 10, 16, 19, 25, 255);
            float fill = ibw * ((float)rows[i].value / (float)rows[i].max_v);
            draw_rect_fill(ren, ibx, ry + 3, fill, 10,
                           sel ? 95 : 75, sel ? 205 : 135, sel ? 255 : 185, 255);

            SDL_SetRenderDrawColor(ren, 130, 145, 170, 255);
            SDL_RenderDebugText(ren, 940, ry + 4, rows[i].note);
        }

        /* Save/Status footer inside right panel */
        draw_rect_fill(ren, 580, 684, 512, 50, 19, 23, 30, 255);
        draw_rect_outline(ren, 580, 684, 512, 50, 48, 56, 72, 255);
        if (g_toast[0] && SDL_GetTicks() < g_toast_until) {
            SDL_SetRenderDrawColor(ren, 110, 240, 165, 255);
            SDL_RenderDebugTextFormat(ren, 590, 694, "%s", g_toast);
        } else {
            SDL_SetRenderDrawColor(ren, 155, 175, 200, 255);
            SDL_RenderDebugTextFormat(ren, 590, 694, "Output file: %s", g_cal_path);
        }
        SDL_SetRenderDrawColor(ren, 135, 150, 175, 255);
        SDL_RenderDebugText(ren, 590, 714, "[M] Map Wizard  [S] Save  [W] Save+woof.cfg  [Q] Quit");

        draw_wizard_overlay(ren, &wiz);

        SDL_RenderPresent(ren);
        SDL_Delay(16);
    }

    if (pad) SDL_CloseGamepad(pad);
    if (joy) SDL_CloseJoystick(joy);
    SDL_DestroyRenderer(ren);
    SDL_DestroyWindow(win);
    SDL_Quit();
    return 0;
}
