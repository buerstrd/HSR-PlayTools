#include <dlfcn.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <stdint.h>
// Only exact, verified arm64 UnityFramework builds may install the bridge.
// The entry trampoline copies four instructions verbatim, so the prologue
// must also match the inspected position-independent instructions.
typedef struct {
    uint8_t uuid[16];
    uintptr_t entry, pc_mode, input_table;
    uint32_t entry_words[4], pc_words[2];
} UnityLayout;

static const UnityLayout unity48 = { // 4.8.0
        {0x4e, 0x62, 0xc6, 0xf8, 0x31, 0x44, 0x3a, 0xad, 0xb0, 0x71, 0x51, 0x10, 0xe0, 0xb6, 0x55, 0xc4},
        0x1015ba50, 0x2858744, 0x166ce5e0,
        {0xd10103ff, 0xa90157f6, 0xa9024ff4, 0xa9037bfd}, {0xa9be4ff4, 0xa9017bfd}
    };

static bool verified_layout(const struct mach_header *header, uintptr_t base) {
    if (header->magic!=MH_MAGIC_64 || header->cputype!=CPU_TYPE_ARM64 ||
        (uintptr_t)header!=base) return false;
    const uint8_t *p=(const uint8_t *)header+sizeof(struct mach_header_64);
    size_t remaining=header->sizeofcmds;
    for (uint32_t i=0;i<header->ncmds;i++) {
        if (remaining<sizeof(struct load_command)) return false;
        const struct load_command *cmd=(const void *)p;
        if (cmd->cmdsize<sizeof(*cmd) || cmd->cmdsize>remaining) return false;
        if (cmd->cmd==LC_UUID && cmd->cmdsize==sizeof(struct uuid_command)) {
            const struct uuid_command *id=(const void *)p;
            return !memcmp(id->uuid,unity48.uuid,sizeof(unity48.uuid)) &&
                   !memcmp((const void *)(base+unity48.entry),unity48.entry_words,sizeof(unity48.entry_words)) &&
                   !memcmp((const void *)(base+unity48.pc_mode),unity48.pc_words,sizeof(unity48.pc_words));
        }
        remaining-=cmd->cmdsize;
        p+=cmd->cmdsize;
    }
    return false;
}

#include "embedded_lua.h"

/* PlayCover loads this plugin. Fixed-address hooks affect private process memory;
 * game binaries on disk remain unchanged. Lua stays on its calling main thread. */
typedef struct lua_State lua_State;
typedef int (*PCall)(lua_State *, int, int, int);
static PCall original_pcall;
static _Thread_local bool entering;
static bool script_initialized;
static double capture_retry_at;
static double initialization_not_before;
static char *startup_bytecode;
static size_t startup_bytecode_size;
static bool ready;
static void *unity_handle;
static int (*gettop)(lua_State *);
static void (*settop)(lua_State *, int);
static const char *(*tolstring)(lua_State *, int, size_t *);
static char *(*compile_source)(const char *, size_t, void *, size_t *);
static int (*load_chunk)(lua_State *, const char *, const char *, size_t, int);
static double (*tonumberx)(lua_State *, int, int *);
static void (*pushnumber)(lua_State *, double);
static void (*pushstring)(lua_State *, const char *);
static void (*pushclosure)(lua_State *, int (*)(lua_State *), const char *, int, void *);
static void (*setglobal)(lua_State *, const char *);
static void (*getfield)(lua_State *, int, const char *);
static int (*luatype)(lua_State *, int);
static const char *(*luatypename)(lua_State *, int);
static int last_ui_input_frame = -1;
static uintptr_t unity_slide;
typedef struct ScaleBaseline {
    int id, mode;
    double x, y, factor;
    bool live;
    struct ScaleBaseline *next;
} ScaleBaseline;
enum { SCALE_BITS = 9, SCALE_BUCKETS = 1 << SCALE_BITS };
static ScaleBaseline *baselines[SCALE_BUCKETS];
static size_t new_baselines;

static ScaleBaseline **scale_bucket(int id) {
    return &baselines[((uint32_t)id * 2654435761u) >> (32 - SCALE_BITS)];
}

/* Only sweep after a full snapshot, including inactive scalers. An interrupted
 * pass leaves all originals intact until the next complete snapshot. */
static int scale_sweep(lua_State *L) {
    int valid=0;
    double value=tonumberx(L,1,&valid);
    if (valid) {
        if (!(value >= INT32_MIN && value <= INT32_MAX)) return 0;
        int id=(int)value;
        for (ScaleBaseline *b=*scale_bucket(id); b; b=b->next)
            if (b->id==id) b->live=true;
        return 0;
    }
    size_t length=0;
    const char *action=tolstring(L,1,&length);
    if (!action) return 0;
    if (length==5 && !memcmp(action,"begin",5)) {
        bool due = new_baselines >= 256;
        if (due) {
            for (size_t i=0; i<SCALE_BUCKETS; ++i)
                for (ScaleBaseline *b=baselines[i]; b; b=b->next) b->live=false;
        }
        pushnumber(L, due ? 1 : 0);
        return 1;
    }
    if (length==6 && !memcmp(action,"commit",6)) {
        for (size_t i=0; i<SCALE_BUCKETS; ++i) {
            ScaleBaseline **link=&baselines[i];
            while (*link) {
                ScaleBaseline *b=*link;
                if (b->live) link=&b->next;
                else { *link=b->next; free(b); }
            }
        }
        new_baselines=0;
    }
    return 0;
}

static int display_version(lua_State *L) {
    pushstring(L, HSR_DISPLAY_VERSION);
    return 1;
}

/* Process-wide originals survive changes of Lua environment and Lua VM. */
static int scale_baseline(lua_State *L) {
    int valid = 0;
    double input[5];
    for (int i = 0; i < 5; ++i) {
        input[i] = tonumberx(L, i + 1, &valid);
        if (!valid) return 0;
    }
    int id = (int)input[0], mode = (int)input[1];
    ScaleBaseline **bucket=scale_bucket(id);
    ScaleBaseline *found=*bucket;
    while (found && (found->id!=id || found->mode!=mode)) found=found->next;
    if (!found) {
        found=malloc(sizeof(*found));
        if (!found) return 0;
        *found=(ScaleBaseline){id, mode, input[2], input[3], input[4], true, *bucket};
        *bucket=found;
        ++new_baselines;
    }
    pushnumber(L, found->x); pushnumber(L, found->y); pushnumber(L, found->factor);
    return 3;
}

/* ARM64 fixed-address hook. Trampoline instructions are copied from memory. */
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <sys/mman.h>
#include <libkern/OSCacheControl.h>

static bool runtime_write(void *target, const void *source, size_t size) {
    uintptr_t page=(uintptr_t)getpagesize();
    uintptr_t first=(uintptr_t)target & ~(page-1);
    uintptr_t last=((uintptr_t)target+size+page-1) & ~(page-1);
    if (mach_vm_protect(mach_task_self(),first,last-first,false,
        VM_PROT_READ|VM_PROT_WRITE|VM_PROT_COPY)!=KERN_SUCCESS) return false;
    memcpy(target,source,size);
    kern_return_t result=mach_vm_protect(mach_task_self(),first,last-first,false,
        VM_PROT_READ|VM_PROT_EXECUTE);
    sys_icache_invalidate(target,size);
    return result==KERN_SUCCESS;
}
static void runtime_jump(void *out, uintptr_t destination) {
    const uint32_t branch[]={0x58000050,0xd61f0200}; // ldr x16,#8; br x16
    memcpy(out,branch,sizeof(branch));
    memcpy((unsigned char *)out+8,&destination,sizeof(destination));
}
static void *runtime_trampoline(const void *entry) {
    uint32_t instructions[4];
    memcpy(instructions,entry,sizeof(instructions));
    size_t size=(size_t)getpagesize();
    void *code=mmap(NULL,size,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
    if (code==MAP_FAILED) return NULL;
    memcpy(code,instructions,sizeof(instructions));
    runtime_jump((unsigned char *)code+16,(uintptr_t)entry+16);
    if (mprotect(code,size,PROT_READ|PROT_EXEC)!=0) { munmap(code,size); return NULL; }
    sys_icache_invalidate(code,32);
    return code;
}

static unsigned long ui_left_press,ui_left_release;
/* Native keyboard and mouse bridge. */
/* Local AppKit events -> Unity's existing legacy-input icall slots.
 * Only this app receives events. No global input monitor or key logging. */
#include <objc/runtime.h>
#include <objc/message.h>
#include <CoreGraphics/CGGeometry.h>
#include <math.h>

typedef struct { float x, y; } HSRFloat2;
typedef struct { float x, y, z; } HSRFloat3;
typedef struct { float x, y, z, w; } HSRQuaternion;
static id mouse_monitor;
static bool mouse_bridge_active, mouse_position_valid;
static double mouse_pending_x, mouse_pending_y, mouse_pending_wx, mouse_pending_wy;
static double mouse_frame_x, mouse_frame_y, mouse_frame_wx, mouse_frame_wy;
static double mouse_window_x, mouse_window_y;
static double mouse_screen_width = 3840, mouse_screen_height = 2160;
static int mouse_frame = -1;
static bool ui_left_held;
static bool hud_buttons, hud_pressed, hud_released, hud_cancelled;
static CGPoint hud_down, hud_up;
static bool hud_hover;
static int capture_ready_frame=-1;
static bool (*original_cursor_visible)(void);
static int (*original_cursor_lock)(void);

static int (*unity_frame_count)(void);
static float (*original_axis_raw)(void *);
static float (*original_axis)(void *);
static void (*original_mouse_position)(HSRFloat3 *);
static void (*original_gyro_gravity)(int, HSRFloat3 *);
static void (*original_gyro_attitude)(int, HSRQuaternion *);
static bool gyro_pointer_active, gyro_pointer_inside;
static CGPoint gyro_pointer_position;
static HSRQuaternion gyro_pointer_tilt;
static void (*original_scroll_delta)(HSRFloat2 *);

/* Focus-scoped macOS relative mouse capture for the iOS native PC controls. */
static void set_input_key(int key, bool down);
static void reset_input_keys(void);
static void clear_panel_keys(void);
static bool panel_keyboard_blocked, panel_escape_pending, panel_escape_held;
static bool capture_requested, capture_active, capture_feature_enabled;
static bool scene_mouse_passthrough=true;
static bool capture_api_ready;
static bool capture_waits_for_alt=true;
static bool initial_world_capture_used;
static id game_system_cursor;
static bool system_cursor_enabled;
static uintptr_t motion_window;
static double warp_motion_until;
static bool mouse_rebase_pending;
static bool warp_motion_suppressed(void) {
    if (!warp_motion_until) return false;
    if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e9 < warp_motion_until) return true;
    warp_motion_until = 0;
    return false;
}
static void show_system_cursor(void) {
    if (!system_cursor_enabled) return;
    system_cursor_enabled=false;
    id arrow=((id (*)(id,SEL))objc_msgSend)((id)objc_getClass("NSCursor"),sel_registerName("arrowCursor"));
    ((void (*)(id,SEL))objc_msgSend)(arrow,sel_registerName("set"));
}
static void apply_game_cursor(void) {
    id cursor=game_system_cursor;
    if (system_cursor_enabled && cursor && !capture_active)
        ((void (*)(id,SEL))objc_msgSend)(cursor,sel_registerName("set"));
}
static int system_cursor_image(lua_State *L) {
    size_t length=0;
    const char *encoded=tolstring(L,1,&length);
    if (encoded && length>0 && length<1048576) {
        id text=((id (*)(id,SEL,const char *))objc_msgSend)((id)objc_getClass("NSString"),sel_registerName("stringWithUTF8String:"),encoded);
        id bytes=((id (*)(id,SEL))objc_msgSend)((id)objc_getClass("NSData"),sel_registerName("alloc"));
        bytes=((id (*)(id,SEL,id,unsigned long))objc_msgSend)(bytes,sel_registerName("initWithBase64EncodedString:options:"),text,0);
        id image=((id (*)(id,SEL))objc_msgSend)((id)objc_getClass("NSImage"),sel_registerName("alloc"));
        image=((id (*)(id,SEL,id))objc_msgSend)(image,sel_registerName("initWithData:"),bytes);
        if (image) {
            CGSize size={32,32};
            ((void (*)(id,SEL,CGSize))objc_msgSend)(image,sel_registerName("setSize:"),size);
            id cursor=((id (*)(id,SEL))objc_msgSend)((id)objc_getClass("NSCursor"),sel_registerName("alloc"));
            CGPoint hotspot={0,0};
            cursor=((id (*)(id,SEL,id,CGPoint))objc_msgSend)(cursor,sel_registerName("initWithImage:hotSpot:"),image,hotspot);
            if (cursor) {
                if (game_system_cursor) ((void (*)(id,SEL))objc_msgSend)(game_system_cursor,sel_registerName("release"));
                game_system_cursor=cursor;
            }
            ((void (*)(id,SEL))objc_msgSend)(image,sel_registerName("release"));
        }
        if (bytes) ((void (*)(id,SEL))objc_msgSend)(bytes,sel_registerName("release"));
    }
    apply_game_cursor();
    pushnumber(L,game_system_cursor?1:0);
    return 1;
}
static bool alt_toggle_mode=true, alt_release_latched, alt_physical_previous;
static int (*warp_mouse_cursor)(CGPoint);

static bool alt_release_state(bool held, bool focused, bool eligible) {
    if (!focused) alt_release_latched=false;
    else if (eligible && alt_toggle_mode && held && !alt_physical_previous) alt_release_latched=!alt_release_latched;
    alt_physical_previous=held;
    return alt_toggle_mode ? alt_release_latched : held;
}
static int (*associate_mouse_cursor)(bool);

static bool native_alt_held(void) {
    Class event_class = objc_getClass("NSEvent");
    if (!event_class) return false;
    unsigned long flags = ((unsigned long (*)(id, SEL))objc_msgSend)
        ((id)event_class, sel_registerName("modifierFlags"));
    return (flags & (1UL << 19)) != 0; /* NSEventModifierFlagOption */
}

static id native_focused_window(void) {
    Class app_class = objc_getClass("NSApplication");
    if (!app_class) return nil;
    id app = ((id (*)(id, SEL))objc_msgSend)((id)app_class, sel_registerName("sharedApplication"));
    bool active = ((bool (*)(id, SEL))objc_msgSend)(app, sel_registerName("isActive"));
    return active ? ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow")) : nil;
}

static bool native_app_focused(void) { return native_focused_window() != nil; }

/* Reuse focus for Unity key polling only. AppKit events and capture still
 * query live state, including while Unity is paused. */
static int key_focus_frame = -1;
static bool key_focus_value;
static bool key_input_focused(int frame) {
    if (frame < 0 || !capture_api_ready) return native_app_focused();
    if (frame != key_focus_frame) {
        key_focus_value = native_app_focused();
        key_focus_frame = frame;
    }
    return key_focus_value;
}

static int window_focused(lua_State *L) {
    pushnumber(L, native_app_focused() ? 1 : 0);
    return 1;
}

static bool sample_alt_release(bool focused) {
    bool held = native_alt_held();
    if (panel_keyboard_blocked) { alt_physical_previous=held; return true; }
    if (!focused) capture_waits_for_alt = true;
    if (capture_waits_for_alt) {
        bool pressed = focused && !scene_mouse_passthrough && held && !alt_physical_previous;
        alt_physical_previous = held;
        alt_release_latched = false;
        if (!pressed) return true;
        capture_waits_for_alt = false;
        return false;
    }
    return alt_release_state(held,focused,!scene_mouse_passthrough);
}

static bool native_alt_released(void) {
    return sample_alt_release(native_app_focused());
}

static void center_mouse_cursor(void) {
    if (!warp_mouse_cursor) return;
    id app=((id (*)(id,SEL))objc_msgSend)((id)objc_getClass("NSApplication"),sel_registerName("sharedApplication"));
    id window=((id (*)(id,SEL))objc_msgSend)(app,sel_registerName("keyWindow"));
    if (!window) return;
    id view=((id (*)(id,SEL))objc_msgSend)(window,sel_registerName("contentView"));
    CGRect bounds=((CGRect (*)(id,SEL))objc_msgSend)(view,sel_registerName("bounds"));
    CGPoint point={bounds.origin.x+bounds.size.width/2,bounds.origin.y+bounds.size.height/2};
    point=((CGPoint (*)(id,SEL,CGPoint,id))objc_msgSend)(view,sel_registerName("convertPoint:toView:"),point,nil);
    point=((CGPoint (*)(id,SEL,CGPoint))objc_msgSend)(window,sel_registerName("convertPointToScreen:"),point);
    id screens=((id (*)(id,SEL))objc_msgSend)((id)objc_getClass("NSScreen"),sel_registerName("screens"));
    id primary=((id (*)(id,SEL,unsigned long))objc_msgSend)(screens,sel_registerName("objectAtIndex:"),0);
    CGRect frame=((CGRect (*)(id,SEL))objc_msgSend)(primary,sel_registerName("frame"));
    point.y=frame.origin.y+frame.size.height-point.y;
    mouse_rebase_pending=true;
    warp_motion_until=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e9+0.06;
    mouse_pending_x=mouse_pending_y=mouse_frame_x=mouse_frame_y=0;
    mouse_window_x=mouse_screen_width/2; mouse_window_y=mouse_screen_height/2;
    mouse_position_valid=true;
    warp_mouse_cursor(point);
}

static void release_mouse_capture(void) {
    if (!capture_active) return;
    if (associate_mouse_cursor) associate_mouse_cursor(true);
    ((void (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSCursor"), sel_registerName("unhide"));
    capture_active = false;
    set_input_key(325,false);
    mouse_pending_x = mouse_pending_y = mouse_frame_x = mouse_frame_y = 0;
}

static bool capture_available(void) {
    return capture_api_ready && (!capture_retry_at ||
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e9 >= capture_retry_at);
}

static void update_mouse_capture(bool focused, bool alt) {
    bool engage = capture_requested && !scene_mouse_passthrough && focused && !alt;
    if (!engage) { capture_ready_frame=-1; release_mouse_capture(); return; }
    if (capture_active || !capture_available()) return;
    /* Allow the UI release/touch-end to finish before recentering. */
    if (ui_left_held) { capture_ready_frame=-1; return; }
    int frame=unity_frame_count ? unity_frame_count() : -1;
    if (capture_ready_frame<0) { capture_ready_frame=frame; return; }
    if (frame<=capture_ready_frame+1) return;
    capture_ready_frame=-1;
    center_mouse_cursor();
    int result = associate_mouse_cursor(false);
    if (result != 0) {
        capture_retry_at = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e9 + 2.0;
        return;
    }
    ((void (*)(id, SEL))objc_msgSend)((id)objc_getClass("NSCursor"), sel_registerName("hide"));
    capture_retry_at = 0;
    capture_active = true;
    mouse_pending_x = mouse_pending_y = mouse_frame_x = mouse_frame_y = 0;
}

static id capture_notification_name(const char *name) {
    return ((id (*)(id, SEL, const char *))objc_msgSend)
        ((id)objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), name);
}

static void install_cursor_capture(void) {
    if (capture_api_ready) return;
    *(void **)(&warp_mouse_cursor) = dlsym(RTLD_DEFAULT, "CGWarpMouseCursorPosition");
    *(void **)(&associate_mouse_cursor) = dlsym(RTLD_DEFAULT, "CGAssociateMouseAndMouseCursorPosition");
    if (!associate_mouse_cursor || !objc_getClass("NSCursor")) return;
    id center = ((id (*)(id, SEL))objc_msgSend)
        ((id)objc_getClass("NSNotificationCenter"), sel_registerName("defaultCenter"));
    SEL observe = sel_registerName("addObserverForName:object:queue:usingBlock:");
    id (*add_observer)(id, SEL, id, id, id, void (^)(id)) =
        (id (*)(id, SEL, id, id, id, void (^)(id)))objc_msgSend;
    void (^release_on_focus_loss)(id) = ^(id notification) {
        (void)notification;
        key_focus_frame = -1;
        motion_window = 0;
        show_system_cursor();
        reset_input_keys();
        panel_escape_held=panel_escape_pending=false;
        capture_waits_for_alt = true;
        alt_physical_previous = native_alt_held();
        capture_requested = false;
        alt_release_latched=false;
        release_mouse_capture();
    };
    add_observer(center, observe, capture_notification_name("NSApplicationDidResignActiveNotification"),
                 nil, nil, release_on_focus_loss);
    add_observer(center, observe, capture_notification_name("NSWindowDidResignKeyNotification"),
                 nil, nil, release_on_focus_loss);
    add_observer(center, observe, capture_notification_name("NSApplicationWillTerminateNotification"),
                 nil, nil, release_on_focus_loss);
    void (^invalidate_focus)(id) = ^(id notification) {
        (void)notification;
        key_focus_frame = -1;
        motion_window = 0;
    };
    add_observer(center, observe, capture_notification_name("NSApplicationDidBecomeActiveNotification"),
                 nil, nil, invalidate_focus);
    add_observer(center, observe, capture_notification_name("NSWindowDidBecomeKeyNotification"),
                 nil, nil, invalidate_focus);
    atexit(release_mouse_capture);
    capture_api_ready = true;
}

static int mouse_capture(lua_State *L) {
    int valid = 0;
    double requested = tonumberx(L, 1, &valid);
    // Hover is resolved before mouseDown so ordinary drags go straight
    // through AppKit without replaying or rescaling the first movement.
    if (valid && requested==-19) {
        hud_hover=hud_buttons;
        return 0;
    }
    if (valid && (requested==-17 || requested==-18)) {
        hud_buttons=requested==-17;
        hud_hover=false;
        if (!hud_buttons) {
            if (hud_pressed) hud_cancelled=true;
            hud_released=false;
            return 0;
        }
        if (!hud_released) return 0;
        hud_released=false;
        pushnumber(L,hud_down.x); pushnumber(L,hud_down.y);
        pushnumber(L,hud_up.x); pushnumber(L,hud_up.y);
        return 4;
    }
    if (valid && (requested==-14 || requested==-15)) {
        bool blocked=requested==-14;
        if (blocked!=panel_keyboard_blocked) clear_panel_keys();
        panel_keyboard_blocked=blocked;
        panel_escape_pending=false;
        alt_physical_previous=native_alt_held();
        if (blocked) { capture_requested=false; release_mouse_capture(); }
        return 0;
    }
    if (valid && requested==-16) {
        pushnumber(L,panel_escape_pending?1:0);
        panel_escape_pending=false;
        return 1;
    }
    if (valid && requested==-13) {
        pushnumber(L,(double)ui_left_press);
        pushnumber(L,(double)ui_left_release);
        return 2;
    }
    if (valid && requested==-12) {
        pushnumber(L,alt_toggle_mode?1:0);
        return 1;
    }
    if (valid && requested==-11) {
        // Process-owned latch survives Lua VM and login-session recreation.
        if (!initial_world_capture_used && native_app_focused()) {
            initial_world_capture_used=true;
            capture_waits_for_alt=false;
            alt_release_latched=false;
            alt_physical_previous=native_alt_held();
        }
        pushnumber(L,initial_world_capture_used?1:0);
        return 1;
    }
    if (valid && requested==-10) {
        // UI and session replacement must not discard the player's Alt choice.
        panel_keyboard_blocked=false;
        panel_escape_pending=false;
        clear_panel_keys();
        capture_requested=false;
        scene_mouse_passthrough=true;
        alt_physical_previous=native_alt_held();
        reset_input_keys();
        release_mouse_capture();
        show_system_cursor();
    }
    if (valid && requested==-9) {
        pushnumber(L,warp_motion_suppressed()?1:0);
        pushnumber(L,!capture_active && !ui_left_held && capture_available() ? 1 : 0);
        return 2;
    }
    if (valid && (requested==-7 || requested==-8)) {
        if (requested==-7 && native_app_focused()) { system_cursor_enabled=true;apply_game_cursor(); }
        else show_system_cursor();
        return 0;
    }
    if (valid && (requested == -2 || requested == -3)) {
        bool toggle=requested == -2;
        if (toggle!=alt_toggle_mode) {
            alt_toggle_mode=toggle;
            alt_release_latched=false;
            alt_physical_previous=native_alt_held();
        }
    }
    if (valid && (requested == -5 || requested == -6)) {
        scene_mouse_passthrough = requested == -5;
        if (scene_mouse_passthrough) {
            capture_requested=false;
            capture_ready_frame=-1;
            release_mouse_capture();
        }
    }
    if (valid && (requested == 0 || requested == 1)) {
        capture_feature_enabled = true;
        capture_requested = requested == 1;
        bool focused = native_app_focused();
        bool alt = sample_alt_release(focused);
        update_mouse_capture(focused, alt);
        pushnumber(L, alt ? 1 : 0);
    } else {
        pushnumber(L, native_alt_released() ? 1 : 0);
    }
    pushnumber(L, capture_active ? 1 : 0);
    return 2;
}

/* Per-key held state and per-frame edges; repeated keyDown never releases
 * another key. AppKit and Unity input sampling run on the main thread. */
static bool key_held[512], key_pending_down[512], key_pending_up[512];
static bool key_down_frame[512], key_up_frame[512];
static int key_sample_frame = -1;
static double mouse_sensitivity = 3.0;
static double wheel_sensitivity = 3.0;
static bool (*original_key_held)(int), (*original_key_down)(int), (*original_key_up)(int);
static bool (*original_button_held)(int), (*original_button_down)(int), (*original_button_up)(int);
static int mac_key_to_unity(unsigned short key) {
    static const int map[128] = {
        [0]='a',[1]='s',[2]='d',[3]='f',[4]='h',[5]='g',[6]='z',[7]='x',
        [8]='c',[9]='v',[11]='b',[12]='q',[13]='w',[14]='e',[15]='r',
        [16]='y',[17]='t',[18]='1',[19]='2',[20]='3',[21]='4',[22]='6',
        [23]='5',[24]='=',[25]='9',[26]='7',[27]='-',[28]='8',[29]='0',
        [30]=']',[31]='o',[32]='u',[33]='[',[34]='i',[35]='p',[36]=13,
        [37]='l',[38]='j',[39]=39,[40]='k',[41]=';',[42]=92,[43]=',',
        [44]='/',[45]='n',[46]='m',[47]='.',[48]=9,[49]=32,[50]=96,
        [51]=8,[53]=27,[55]=310,[54]=309,[56]=304,[60]=303,[58]=308,
        [61]=307,[59]=306,[62]=305,[123]=276,[124]=275,[125]=274,[126]=273
    };
    return key < 128 ? map[key] : 0;
}
static void set_input_key(int key, bool down) {
    if (key <= 0 || key >= 512 || key_held[key] == down) return;
    key_held[key] = down;
    if (down) key_pending_down[key] = true; else key_pending_up[key] = true;
}
static void reset_input_keys(void) {
    hud_buttons=hud_pressed=hud_released=hud_hover=false;
    ui_left_held=false;
    capture_ready_frame=-1;
    // Preserve release edges, but never replay a press or a wheel delta after focus loss.
    memset(key_pending_down,0,sizeof(key_pending_down));
    memset(key_down_frame,0,sizeof(key_down_frame));
    for (int i=1;i<512;i++) set_input_key(i, false);
    mouse_pending_x=mouse_pending_y=mouse_frame_x=mouse_frame_y=0;
    mouse_pending_wx=mouse_pending_wy=mouse_frame_wx=mouse_frame_wy=0;
    mouse_rebase_pending=false;
    warp_motion_until=0;
    mouse_position_valid=false;
}
static void clear_panel_keys(void) {
    memset(key_held,0,323*sizeof(*key_held));
    memset(key_pending_down,0,323*sizeof(*key_pending_down));
    memset(key_pending_up,0,323*sizeof(*key_pending_up));
    memset(key_down_frame,0,323*sizeof(*key_down_frame));
    memset(key_up_frame,0,323*sizeof(*key_up_frame));
}
static void sample_key_edges(void) {
    int frame = unity_frame_count ? unity_frame_count() : -1;
    if (frame == key_sample_frame) return;
    key_sample_frame = frame;
    memcpy(key_down_frame,key_pending_down,sizeof(key_down_frame));
    memcpy(key_up_frame,key_pending_up,sizeof(key_up_frame));
    memset(key_pending_down,0,sizeof(key_pending_down));
    memset(key_pending_up,0,sizeof(key_pending_up));
}
static bool managed_keys[512];
static void initialize_managed_keys(void) {
    for (unsigned short i=0; i<128; i++) {
        int key = mac_key_to_unity(i);
        if (key > 0 && key < 512) managed_keys[key] = true;
    }
    managed_keys[323] = managed_keys[324] = managed_keys[325] = true;
}
static bool managed_key(int key) {
    return key > 0 && key < 512 && managed_keys[key];
}
static bool input_value(int key, int kind) {
    sample_key_edges();
    if (!key_input_focused(key_sample_frame)) return false;
    /* Right-button actions remain available in UI and minigames without capture. */
    if ((key==323 || key==325) && (!capture_active || native_alt_released())) return false;
    if (key<=0 || key>=512) return false;
    if (key == 304 && !scene_mouse_passthrough) {
        bool sprint = kind==0 ? key_held[324] : kind==1 ? key_down_frame[324] : key_up_frame[324];
        if (sprint) return true;
    }
    return kind==0 ? key_held[key] : kind==1 ? key_down_frame[key] : key_up_frame[key];
}
static bool read_key(int key, int kind, bool (*fallback)(int)) {
    if (panel_keyboard_blocked && (key < 323 || key > 325)) return false;
    return managed_key(key) ? input_value(key, kind) : fallback(key);
}

static bool read_button(int key, int kind, bool (*fallback)(int)) {
    if (key==0 && hud_pressed) return false;
    if (key == 1) return input_value(324, kind);
    if (scene_mouse_passthrough && !capture_active) return native_app_focused() && fallback(key);
    return key >= 0 && key <= 2 ? input_value(323 + key, kind) : fallback(key);
}

static bool native_key_held(int key) { return read_key(key, 0, original_key_held); }
static bool native_key_down(int key) { return read_key(key, 1, original_key_down); }
static bool native_key_up(int key) { return read_key(key, 2, original_key_up); }
static bool native_button_held(int key) { return read_button(key, 0, original_button_held); }
static bool native_button_down(int key) { return read_button(key, 1, original_button_down); }
static bool native_button_up(int key) { return read_button(key, 2, original_button_up); }

static int sensitivity_setting(lua_State *L) {
    int valid=0; double value=tonumberx(L,1,&valid);
    if (valid && isfinite(value) && value>=0.25 && value<=5.0) mouse_sensitivity=value;
    double wheel = tonumberx(L,2,&valid);
    if (valid && isfinite(wheel) && wheel>=0.5 && wheel<=10.0) wheel_sensitivity=wheel;
    return 0;
}

static void mouse_sample_frame(void) {
    int frame = unity_frame_count ? unity_frame_count() : -1;
    if (frame == mouse_frame) return;
    mouse_frame = frame;
    bool suppress=warp_motion_suppressed();
    mouse_frame_x = suppress ? 0 : mouse_pending_x;
    mouse_frame_y = suppress ? 0 : mouse_pending_y;
    mouse_frame_wx = mouse_pending_wx; mouse_frame_wy = mouse_pending_wy;
    mouse_pending_x = mouse_pending_y = mouse_pending_wx = mouse_pending_wy = 0;
}

static int mouse_axis_name(void *string) {
    if (!string) return 0;
    int32_t length = 0;
    memcpy(&length, (const char *)string + 16, 4);
    if (length < 1 || length > 32) return 0;
    static const char *names[] = {"Mouse X", "Mouse Y", "Mouse ScrollWheel"};
    for (int n = 0; n < 3; ++n) {
        if ((int)strlen(names[n]) != length) continue;
        bool same = true;
        for (int i = 0; i < length; ++i) {
            uint16_t c;
            memcpy(&c, (const char *)string + 20 + i * 2, 2);
            unsigned char expected = (unsigned char)names[n][i];
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
            if (expected >= 'A' && expected <= 'Z') expected += 'a' - 'A';
            if (c != expected) { same = false; break; }
        }
        if (same) return n + 1;
    }
    return 0;
}

static float mouse_axis_value(int axis) {
    mouse_sample_frame();
    if (axis <= 2 && capture_feature_enabled && !capture_active) return 0;
    float value = (float)(axis == 1 ? mouse_frame_x : axis == 2 ? mouse_frame_y : mouse_frame_wy * wheel_sensitivity);
    return value;
}

static float read_axis(void *name, float (*fallback)(void *)) {
    int axis = mouse_axis_name(name);
    if (panel_keyboard_blocked && axis!=3) return 0;
    if (axis && axis<=2 && warp_motion_suppressed()) return 0;
    if (axis && axis<=2 && capture_feature_enabled) {
        if (capture_active) return mouse_axis_value(axis);
        /* Free-pointer motion is UI input; only a held-button drag owns
         * camera axes. Do not leave idle UI movement in the game's axes. */
        if (!ui_left_held || hud_pressed) return 0;
    }
    float original = fallback(name);
    return axis && fabsf(original) < 0.00001f ? mouse_axis_value(axis) : original;
}

static float native_axis_raw(void *name) { return read_axis(name, original_axis_raw); }
static float native_axis(void *name) { return read_axis(name, original_axis); }

static bool native_mouse_present(void) { return true; }
static bool native_cursor_visible(void) {
    return capture_active ? false : original_cursor_visible();
}
static int native_cursor_lock(void) {
    return capture_feature_enabled ? (capture_active ? 1 : 0) : original_cursor_lock();
}
static void native_mouse_position(HSRFloat3 *out) {
    original_mouse_position(out);
    if (capture_active) {
        out->x=(float)(mouse_screen_width/2); out->y=(float)(mouse_screen_height/2); out->z=0;
    } else if (mouse_position_valid) {
        out->x = (float)mouse_window_x; out->y = (float)mouse_window_y; out->z = 0;
    }
}

static bool use_gyro_pointer(void) {
    return pthread_main_np() && gyro_pointer_active && !capture_active && !panel_keyboard_blocked;
}

static void native_gyro_gravity(int index, HSRFloat3 *out) {
    original_gyro_gravity(index, out);
    if (!use_gyro_pointer()) return;

    // Rotate the device-space gravity vector by the synthetic tilt.
    HSRQuaternion tilt = gyro_pointer_tilt;
    float x = 2 * tilt.y * out->z;
    float y = -2 * tilt.x * out->z;
    float z = 2 * (tilt.x * out->y - tilt.y * out->x);
    out->x += tilt.w * x + tilt.y * z;
    out->y += tilt.w * y - tilt.x * z;
    out->z += tilt.w * z + tilt.x * y - tilt.y * x;
}

static void native_gyro_attitude(int index, HSRQuaternion *out) {
    original_gyro_attitude(index, out);
    if (!use_gyro_pointer()) return;

    // Apply the inverse device-space tilt to the device attitude.
    HSRQuaternion tilt = gyro_pointer_tilt;
    *out = (HSRQuaternion){
        out->x * tilt.w - out->w * tilt.x + out->z * tilt.y,
        out->y * tilt.w - out->w * tilt.y - out->z * tilt.x,
        out->z * tilt.w - out->x * tilt.y + out->y * tilt.x,
        out->w * tilt.w + out->x * tilt.x + out->y * tilt.y,
    };
}

static bool window_point(id window, id event, CGPoint *position) {
    if (!window) return false;
    id view = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
    if (!view) return false;
    CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(view, sel_registerName("bounds"));
    if (bounds.size.width <= 0 || bounds.size.height <= 0) return false;

    // AppKit can stop sending mouse-moved events as the pointer leaves.
    CGPoint point = ((CGPoint (*)(id, SEL))objc_msgSend)
        (event ? event : window, sel_registerName(event ? "locationInWindow" : "mouseLocationOutsideOfEventStream"));
    point = ((CGPoint (*)(id, SEL, CGPoint, id))objc_msgSend)
        (view, sel_registerName("convertPoint:fromView:"), point, nil);
    double x = (point.x - bounds.origin.x) / bounds.size.width;
    double y = (point.y - bounds.origin.y) / bounds.size.height;
    if (!isfinite(x) || !isfinite(y)) return false;
    *position=(CGPoint){x,y};
    return true;
}

static bool pointer_in_window(CGPoint *position) {
    return window_point(native_focused_window(),nil,position);
}

static void sample_gyro_pointer(void) {
    CGPoint point;
    if (!pointer_in_window(&point)) return;
    double x=point.x, y=point.y;
    bool inside = x >= 0 && x <= 1 && y >= 0 && y <= 1;

    if (inside) {
        gyro_pointer_position = (CGPoint){x, y};
    } else if (gyro_pointer_inside) {
        // Hold the first edge crossed, even when a fast move skips past it.
        double dx = x - gyro_pointer_position.x;
        double dy = y - gyro_pointer_position.y;
        double t = 1;
        if (x < 0) t = fmin(t, -gyro_pointer_position.x / dx);
        if (x > 1) t = fmin(t, (1 - gyro_pointer_position.x) / dx);
        if (y < 0) t = fmin(t, -gyro_pointer_position.y / dy);
        if (y > 1) t = fmin(t, (1 - gyro_pointer_position.y) / dy);
        gyro_pointer_position.x += t * dx;
        gyro_pointer_position.y += t * dy;
    }
    gyro_pointer_inside = inside;
}

static int set_gyro_pointer(lua_State *L) {
    int valid = 0;
    double enabled = tonumberx(L, 1, &valid);
    bool active = valid && enabled == 1;
    if (active && !gyro_pointer_active) {
        gyro_pointer_position = (CGPoint){0.5, 0.5};
        gyro_pointer_inside = true;
        gyro_pointer_tilt = (HSRQuaternion){.w = 1};
    }
    gyro_pointer_active = active;
    if (active && !capture_active && !panel_keyboard_blocked && !warp_motion_suppressed()) {
        CGPoint previous = gyro_pointer_position;
        sample_gyro_pointer();
        if (previous.x == gyro_pointer_position.x && previous.y == gyro_pointer_position.y) return 0;
        double x = 2 * gyro_pointer_position.x - 1;
        double y = 2 * gyro_pointer_position.y - 1;
        double length = hypot(x, y);
        if (length == 0) {
            gyro_pointer_tilt = (HSRQuaternion){.w = 1};
        } else {
            // One rotation reaches the same 90-degree limit at edges and corners.
            double half_angle = (M_PI_2 / 2) * fmax(fabs(x), fabs(y));
            double scale = sin(half_angle) / length;
            gyro_pointer_tilt = (HSRQuaternion){(float)(y * scale), (float)(-x * scale), 0,
                                               (float)cos(half_angle)};
        }
    }
    return 0;
}

static void native_scroll_delta(HSRFloat2 *out) {
    original_scroll_delta(out);
    mouse_sample_frame();
    if (fabsf(out->x) < 0.00001f) out->x = (float)(mouse_frame_wx * wheel_sensitivity);
    if (fabsf(out->y) < 0.00001f) out->y = (float)(mouse_frame_wy * wheel_sensitivity);
}

static int mouse_dimensions(lua_State *L) {
    int valid = 0;
    double width = tonumberx(L, 1, &valid);
    if (!valid || width < 100 || width > 20000) return 0;
    double height = tonumberx(L, 2, &valid);
    if (!valid || height < 100 || height > 20000) return 0;
    mouse_screen_width = width; mouse_screen_height = height;
    // A resize need not generate a mouse event. Sample in the new view coordinates.
    CGPoint position={0.5,0.5};
    mouse_position_valid=capture_active || pointer_in_window(&position);
    if (mouse_position_valid) {
        mouse_window_x=position.x*width;
        mouse_window_y=position.y*height;
    }
    return 0;
}

static bool install_mouse_bridge(void) {
    if (mouse_bridge_active) return true;
    if (!unity_slide || !pthread_main_np()) return false;
    uintptr_t table = unity_slide + unity48.input_table;
    // Verify the whole set before installing any callbacks.
    static const uint16_t slots[] = {0x4e38, 0xc50, 0xc48, 0xd88, 0xd90, 0xcf0, 0x96a8, 0x96b8, 0xc10, 0xc20, 0xc38, 0xc70, 0xc78, 0xc80, 0xbf8, 0xc08};
    for (size_t i=0; i<sizeof(slots)/sizeof(slots[0]); i++) {
        uintptr_t offset=*(uintptr_t *)(table+slots[i])-unity_slide;
        if ((offset&3) || offset<0x4000 || offset>=0x1312eaf0) return false;
    }
    Class events = objc_getClass("NSEvent");
    if (!events) return false;
    initialize_managed_keys();
    const uint64_t mask = (1ULL << 1) | (1ULL << 2) | (1ULL << 3) | (1ULL << 4)
                        | (1ULL << 5) | (1ULL << 6) | (1ULL << 7) | (1ULL << 22)
                        | (1ULL << 10) | (1ULL << 11) | (1ULL << 12) | (1ULL << 25) | (1ULL << 26) | (1ULL << 27);
    id (^handler)(id) = ^id(id event) {
        unsigned long type = ((unsigned long (*)(id, SEL))objc_msgSend)(event, sel_registerName("type"));
        id window = ((id (*)(id, SEL))objc_msgSend)(event, sel_registerName("window"));
        /* Consume recenter movement before UIKit/PlayCover can turn it into
         * mouse or touch input. Button releases still pass through normally. */
        bool motion = type==5 || type==6 || type==7 || type==27;
        if (motion && warp_motion_suppressed()) {
            mouse_pending_x=mouse_pending_y=mouse_frame_x=mouse_frame_y=0;
            return nil;
        }
        /* A warp can leave the first physical event's relative delta based
         * on the old location even after the timed suppression has elapsed. */
        if (motion && mouse_rebase_pending) {
            mouse_rebase_pending=false;
            mouse_pending_x=mouse_pending_y=mouse_frame_x=mouse_frame_y=0;
            return nil;
        }
        bool key_event = type==10 || type==11;
        unsigned short key = 0;
        if (key_event) {
            key=((unsigned short (*)(id,SEL))objc_msgSend)(event,sel_registerName("keyCode"));
            if (key==53 && panel_escape_held) {
                if (type==11) panel_escape_held=false;
                return nil;
            }
            if (panel_keyboard_blocked) {
                if (key==53 && type==10) { panel_escape_pending=true; panel_escape_held=true; }
                return nil;
            }
        }
        if (panel_keyboard_blocked && type==12) return nil;
        bool focused = native_app_focused();
        // A free-cursor HUD click must never also become a PlayCover touch.
        if (type==1 && hud_hover && !capture_active && focused && window==native_focused_window()
            && window_point(window,event,&hud_down) && hud_down.x>=0 && hud_down.x<=1
            && hud_down.y>=0 && hud_down.y<=1) {
            hud_pressed=ui_left_held=true;
            hud_cancelled=hud_released=false;
            return nil;
        }
        if (hud_pressed && (type==6 || type==2)) {
            if (type==6) {
                CGPoint p;
                if (!window_point(window,event,&p) ||
                    hypot((p.x-hud_down.x)*mouse_screen_width,(p.y-hud_down.y)*mouse_screen_height)>20)
                    hud_cancelled=true;
            } else {
                hud_pressed=ui_left_held=false;
                hud_released=!hud_cancelled && hud_buttons && focused && window==native_focused_window()
                    && window_point(window,event,&hud_up);
            }
            return nil;
        }
        if (type==2) ui_left_held=false;
        if ((type==1 || type==2) && window && focused) {
            if (type==1) { ui_left_press++; ui_left_held=true; }
            else ui_left_release++;
        }
        bool alt = sample_alt_release(focused);
        if (type == 12 || key_event) {
            if (alt || !focused) release_mouse_capture();
            if (type == 10) {
                if (key == 53) { /* Escape opens or dismisses the game menu. */
                    capture_requested = false;
                    capture_ready_frame = -1;
                    release_mouse_capture();
                }
                if (key == 48 && !key_held[9]) { /* Tab wheel opening edge */
                    release_mouse_capture();
                    center_mouse_cursor();
                    mouse_window_x = mouse_screen_width / 2;
                    mouse_window_y = mouse_screen_height / 2;
                    mouse_position_valid = true;
                    mouse_pending_x = mouse_pending_y = 0;
                    mouse_frame_x = mouse_frame_y = 0;
                }
            }
        }
        if (key_event) {
            set_input_key(mac_key_to_unity(key), focused && type == 10);
        } else if (type == 12 && focused) {
            unsigned long flags = ((unsigned long (*)(id, SEL))objc_msgSend)(event, sel_registerName("modifierFlags"));
            set_input_key(304,(flags & (1UL<<17))!=0);
            set_input_key(308,(flags & (1UL<<19))!=0);
            set_input_key(306,(flags & (1UL<<18))!=0);
        }
        if ((type==25 || type==26) &&
            ((long (*)(id,SEL))objc_msgSend)(event,sel_registerName("buttonNumber"))==2) {
            set_input_key(325, type==25 && capture_active && !alt && focused);
        }
        if (type>=1 && type<=4) {
            int code = type<=2 ? 323 : 324;
            bool down = type==1 || type==3;
            bool eligible = code == 324 ? focused : capture_active && !alt;
            set_input_key(code, down && eligible);
        }
        if (alt) { set_input_key(323,false); set_input_key(325,false); }
        bool pointer_event = window && ((type >= 1 && type <= 7) || type == 22 || (type >= 25 && type <= 27));
        if (pointer_event && motion_window != (uintptr_t)window) {
            ((void (*)(id, SEL, bool))objc_msgSend)(window, sel_registerName("setAcceptsMouseMovedEvents:"), true);
            motion_window = (uintptr_t)window;
        }
        // During capture Unity reads the center. Only relative motion is needed.
        if (motion && capture_active) {
            double x = ((double (*)(id, SEL))objc_msgSend)(event, sel_registerName("deltaX"));
            double y = ((double (*)(id, SEL))objc_msgSend)(event, sel_registerName("deltaY"));
            if (isfinite(x) && isfinite(y)) {
                mouse_pending_x += x * 0.1 * mouse_sensitivity; mouse_pending_y -= y * 0.1 * mouse_sensitivity;
            }
            return nil;
        }
        if (pointer_event) {
            id view = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
            CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(view, sel_registerName("bounds"));
            CGPoint point = ((CGPoint (*)(id, SEL))objc_msgSend)(event, sel_registerName("locationInWindow"));
            point = ((CGPoint (*)(id, SEL, CGPoint, id))objc_msgSend)
                (view, sel_registerName("convertPoint:fromView:"), point, nil);
            if (bounds.size.width > 0 && bounds.size.height > 0) {
                mouse_window_x = (point.x - bounds.origin.x) * mouse_screen_width / bounds.size.width;
                mouse_window_y = (point.y - bounds.origin.y) * mouse_screen_height / bounds.size.height;
                mouse_position_valid = true;
                if (point.x>=bounds.origin.x && point.y>=bounds.origin.y &&
                    point.x<bounds.origin.x+bounds.size.width && point.y<bounds.origin.y+bounds.size.height)
                    apply_game_cursor();
                else if (system_cursor_enabled) {
                    id arrow=((id (*)(id,SEL))objc_msgSend)((id)objc_getClass("NSCursor"),sel_registerName("arrowCursor"));
                    ((void (*)(id,SEL))objc_msgSend)(arrow,sel_registerName("set"));
                }
            }
        }
        if (type == 22 && focused) {
            bool precise = ((bool (*)(id, SEL))objc_msgSend)(event, sel_registerName("hasPreciseScrollingDeltas"));
            double x = ((double (*)(id, SEL))objc_msgSend)(event, sel_registerName("scrollingDeltaX"));
            double y = ((double (*)(id, SEL))objc_msgSend)(event, sel_registerName("scrollingDeltaY"));
            if (!warp_motion_suppressed() && isfinite(x) && isfinite(y)) {
                double scale = precise ? 0.01 : 0.1;
                mouse_pending_wx += x * scale; mouse_pending_wy += y * scale;
            }
        }
        return event;
    };
    mouse_monitor = ((id (*)(id, SEL, uint64_t, id (^)(id)))objc_msgSend)
        ((id)events, sel_registerName("addLocalMonitorForEventsMatchingMask:handler:"), mask, handler);
    if (!mouse_monitor) return false;
    ((id (*)(id, SEL))objc_msgSend)(mouse_monitor, sel_registerName("retain"));
    unity_frame_count = (void *)*(uintptr_t *)(table + 0x4e38);
    original_axis_raw = (void *)*(uintptr_t *)(table + 0xc50);
    original_axis = (void *)*(uintptr_t *)(table + 0xc48);
    original_mouse_position = (void *)*(uintptr_t *)(table + 0xd88);
    original_scroll_delta = (void *)*(uintptr_t *)(table + 0xd90);
    __atomic_store_n((uintptr_t *)(table + 0xc50), (uintptr_t)native_axis_raw, __ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table + 0xc48), (uintptr_t)native_axis, __ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table + 0xd88), (uintptr_t)native_mouse_position, __ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table + 0xd90), (uintptr_t)native_scroll_delta, __ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table + 0xcf0), (uintptr_t)native_mouse_present, __ATOMIC_RELEASE);
    original_cursor_visible = (void *)*(uintptr_t *)(table + 0x96a8);
    original_cursor_lock = (void *)*(uintptr_t *)(table + 0x96b8);
    __atomic_store_n((uintptr_t *)(table + 0x96a8), (uintptr_t)native_cursor_visible, __ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table + 0x96b8), (uintptr_t)native_cursor_lock, __ATOMIC_RELEASE);
    original_key_held = (void *)*(uintptr_t *)(table+0xc10);
    original_key_up = (void *)*(uintptr_t *)(table+0xc20);
    original_key_down = (void *)*(uintptr_t *)(table+0xc38);
    original_button_held = (void *)*(uintptr_t *)(table+0xc70);
    original_button_down = (void *)*(uintptr_t *)(table+0xc78);
    original_button_up = (void *)*(uintptr_t *)(table+0xc80);
    __atomic_store_n((uintptr_t *)(table+0xc10),(uintptr_t)native_key_held,__ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table+0xc20),(uintptr_t)native_key_up,__ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table+0xc38),(uintptr_t)native_key_down,__ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table+0xc70),(uintptr_t)native_button_held,__ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table+0xc78),(uintptr_t)native_button_down,__ATOMIC_RELEASE);
    __atomic_store_n((uintptr_t *)(table+0xc80),(uintptr_t)native_button_up,__ATOMIC_RELEASE);
    // UnityEngine.Gyroscope.gravity_Internal_Injected
    original_gyro_gravity = (void *)*(uintptr_t *)(table + 0xbf8);
    __atomic_store_n((uintptr_t *)(table + 0xbf8), (uintptr_t)native_gyro_gravity, __ATOMIC_RELEASE);
    // UnityEngine.Gyroscope.attitude_Internal_Injected
    original_gyro_attitude = (void *)*(uintptr_t *)(table + 0xc08);
    __atomic_store_n((uintptr_t *)(table + 0xc08), (uintptr_t)native_gyro_attitude, __ATOMIC_RELEASE);
    install_cursor_capture();
    mouse_bridge_active = true;
    return true;
}

static bool resolve_api(void) {
    if (ready) return true;
    if (!unity_handle) {
        for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
            const char *name = _dyld_get_image_name(i);
            if (name && strstr(name, "/UnityFramework.framework/UnityFramework")) {
                unity_handle = dlopen(name, RTLD_LAZY | RTLD_NOLOAD);
                break;
            }
        }
    }
    if (!unity_handle) return false;
#define RESOLVE(var, name) *(void **)(&var) = dlsym(unity_handle, name)
    RESOLVE(gettop, "lua_gettop");
    RESOLVE(settop, "lua_settop");
    RESOLVE(tolstring, "lua_tolstring");
    RESOLVE(compile_source, "luau_compile");
    RESOLVE(load_chunk, "luau_load");
    RESOLVE(tonumberx, "lua_tonumberx");
    RESOLVE(pushnumber, "lua_pushnumber");
    RESOLVE(pushstring, "lua_pushstring");
    RESOLVE(pushclosure, "lua_pushcclosurek");
    RESOLVE(setglobal, "lua_setglobal");
    RESOLVE(getfield, "lua_getfield");
    RESOLVE(luatype, "lua_type");
    RESOLVE(luatypename, "lua_typename");
#undef RESOLVE
    ready = gettop && settop && tolstring && compile_source && load_chunk
         && tonumberx && pushnumber && pushstring && pushclosure && setglobal && getfield && luatype && luatypename;
    return ready;
}

static void initialize_playtools(lua_State *L) {
    double now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e9;
    if (now < initialization_not_before) return;
    if (!resolve_api()) { initialization_not_before=now+1; return; }
    if (script_initialized) {
        int top = gettop(L);
        getfield(L, -10002, "__HSRNativeInputFrame");
        bool present = strcmp(luatypename(L, luatype(L, -1)), "function") == 0;
        settop(L, top);
        if (present) { install_mouse_bridge(); return; }
        script_initialized = false;
    }
    // Immutable embedded bytecode is shared by subsequent Lua environments.
    if (!startup_bytecode) {
        startup_bytecode = compile_source((const char *)embedded_lua, sizeof(embedded_lua)-1, NULL, &startup_bytecode_size);
        if (!startup_bytecode) { initialization_not_before=now+1; return; }
    }
    int before = gettop(L);
    pushclosure(L, display_version, "HSRVersion", 0, NULL);
    setglobal(L, "__HSRVersion");
    pushclosure(L, scale_baseline, "HSRScaleBaseline", 0, NULL);
    setglobal(L, "__HSRScaleBaseline");
    pushclosure(L, scale_sweep, "HSRScaleSweep", 0, NULL);
    setglobal(L, "__HSRScaleSweep");
    pushclosure(L, sensitivity_setting, "HSRSensitivity", 0, NULL);
    setglobal(L, "__HSRSensitivity");
    pushclosure(L, mouse_dimensions, "HSRMouseDimensions", 0, NULL);
    setglobal(L, "__HSRMouseDimensions");
    pushclosure(L, set_gyro_pointer, "HSRGyroPointer", 0, NULL);
    setglobal(L, "__HSRGyroPointer");
    pushclosure(L, window_focused, "HSRWindowFocused", 0, NULL);
    setglobal(L, "__HSRWindowFocused");
    pushclosure(L, mouse_capture, "HSRMouseCapture", 0, NULL);
    setglobal(L, "__HSRMouseCapture");
    pushclosure(L, system_cursor_image, "HSRCursorImage", 0, NULL);
    setglobal(L, "__HSRCursorImage");
    int result = load_chunk(L, "@HSRPlayTools", startup_bytecode, startup_bytecode_size, 0);
    if (result == 0) result = original_pcall(L, 0, 1, 0);
    if (result == 0) {
        getfield(L, -10002, "__HSRNativeInputFrame");
        script_initialized = strcmp(luatypename(L, luatype(L, -1)), "function") == 0;
        if (!script_initialized) initialization_not_before=now+1;
    } else initialization_not_before=now+1;
    settop(L, before);
    if (script_initialized) install_mouse_bridge();
}

static void process_native_input(lua_State *L) {
    /* Skip repeated global lookups once this frame has been dispatched.
     * Recheck the Lua environment on the next frame, including after login. */
    if (!script_initialized || !mouse_bridge_active) {
        initialize_playtools(L);
        if (!script_initialized || !mouse_bridge_active) return;
    }
    mouse_sample_frame();
    if (mouse_frame == last_ui_input_frame) return;
    int before = gettop(L);
    getfield(L, -10002, "__HSRNativeInputFrame"); /* LUA_GLOBALSINDEX */
    if (strcmp(luatypename(L, luatype(L, -1)), "function") == 0) {
        last_ui_input_frame = mouse_frame;
        original_pcall(L, 0, 0, 0);
    } else {
        script_initialized = false;
    }
    settop(L, before);
}

static int playtools_pcall(lua_State *L, int nargs, int nresults, int errfunc) {
    PCall fn = original_pcall;
    if (!fn) return -1;
    bool nested = entering;
    entering = true;
    int result = fn(L, nargs, nresults, errfunc);
    if (!nested && result == 0 && pthread_main_np()) process_native_input(L);
    entering = nested;
    return result;
}

/* dyld supplies the image before its game initialization runs. */
static void image_added(const struct mach_header *header, intptr_t slide) {
    bool target=false;
    for (uint32_t i=0;i<_dyld_image_count();i++) {
        if (_dyld_get_image_header(i)!=header) continue;
        const char *name=_dyld_get_image_name(i);
        target=name && strstr(name,"/UnityFramework.framework/UnityFramework");
        break;
    }
    if (!target) return;
    uintptr_t base = (uintptr_t)slide;
    if (original_pcall) return;
    if (!verified_layout(header,base)) return;
    unity_slide = base;
    void *trampoline=runtime_trampoline((void *)(base+unity48.entry));
    if (!trampoline) return;
    original_pcall=(PCall)trampoline;
    const uint32_t pc_code[]={0x52800020,0xd65f03c0};
    if (!runtime_write((void *)(base+unity48.pc_mode),pc_code,sizeof(pc_code))) {
        original_pcall=NULL; return;
    }
    unsigned char branch[16];
    runtime_jump(branch,(uintptr_t)playtools_pcall);
    if (!runtime_write((void *)(base+unity48.entry),branch,sizeof(branch))) {
        original_pcall=NULL; return;
    }
}

__attribute__((constructor)) static void initialize(void) {
    initialization_not_before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9 + 3.0;
    _dyld_register_func_for_add_image(image_added);
}
