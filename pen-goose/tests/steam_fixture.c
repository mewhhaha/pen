// Local ABI fixture for native and packaged players. Never loads the Steam client.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int32_t score;
static float speed;
static int callbacks, polls;
static uint8_t active = 1;

static void record(const char *event) {
    FILE *f = fopen(getenv("PEN_TEST_LOG"), "a");
    if (!f) abort();
    fprintf(f, "%s\n", event);
    fclose(f);
}

bool SteamAPI_RestartAppIfNecessary(uint32_t app) {
    if (app != 123456789) abort();
    record("restart");
    return getenv("PEN_TEST_RESTART") != NULL;
}
int SteamAPI_InitFlat(char *error) {
    record("init");
    return getenv("PEN_TEST_REFUSE") != NULL;
}
void SteamAPI_Shutdown(void) { record("shutdown"); }
int SteamAPI_GetHSteamPipe(void) { return 7; }
void SteamAPI_ManualDispatch_Init(void) { record("dispatch"); }
void SteamAPI_ManualDispatch_RunFrame(int pipe) {
    if (pipe != 7) abort();
    ++polls;
    if (!callbacks) callbacks = 1;
}
struct callback { int user, id; uint8_t *data; int size; };
static bool next_call(struct callback *msg);
bool SteamAPI_ManualDispatch_GetNextCallback(int pipe, struct callback *msg) {
    if (callbacks == 2) abort();
    static bool stats_sent;
    if (callbacks == 3 && !stats_sent && getenv("PEN_TEST_STATS")) {
#ifdef _WIN32
        static uint8_t stats[24];
#else
        static uint8_t stats[20];
#endif
        uint64_t id = getenv("PEN_TEST_OTHER") ? 1 : 0x1122334455667788ULL;
        stats[8] = 1;
        memcpy(stats+12, &id, sizeof(id));
        *msg = (struct callback){1, 1101, stats, sizeof(stats)};
        stats_sent = true;
        callbacks = 2;
        return true;
    }
    if (callbacks != 1) return next_call(msg);
    *msg = (struct callback){1, 331, &active, 1};
    callbacks = 2;
    return true;
}
void SteamAPI_ManualDispatch_FreeLastCallback(int pipe) {
    if (callbacks != 2) abort();
    callbacks = 3;
    record("free");
}
void *SteamAPI_SteamUserStats_v013(void) { return &score; }
void *SteamAPI_SteamFriends_v018(void) { return &speed; }
static bool unlocked;
void *SteamAPI_SteamUser_v023(void) { return &score; }
uint64_t SteamAPI_ISteamUser_GetSteamID(void *p) { return 0x1122334455667788ULL; }
uint32_t SteamAPI_ISteamUserStats_GetNumAchievements(void *p) { return 1; }
const char *SteamAPI_ISteamUserStats_GetAchievementName(void *p, uint32_t i) { return i == 0 ? "A" : NULL; }
bool SteamAPI_ISteamUserStats_GetAchievement(void *p, const char *name, bool *value) {
    *value = unlocked;
    return p == &score && !strcmp(name, "A");
}
bool SteamAPI_ISteamUserStats_ResetAllStats(void *p, bool achievements) {
    if (p != &score || !achievements) abort();
    score = 0;
    speed = 0;
    unlocked = false;
    record("reset");
    return true;
}
bool SteamAPI_ISteamUtils_IsOverlayEnabled(void *p) { return true; }

static char cloud[128];
static int stored;
void *SteamAPI_SteamRemoteStorage_v016(void) { return cloud; }
bool SteamAPI_ISteamRemoteStorage_IsCloudEnabledForAccount(void *p) { return true; }
bool SteamAPI_ISteamRemoteStorage_IsCloudEnabledForApp(void *p) { return !getenv("PEN_TEST_OFF"); }
int SteamAPI_ISteamRemoteStorage_GetFileCount(void *p) { return 1; }
const char *SteamAPI_ISteamRemoteStorage_GetFileNameAndSize(void *p, int i, int *n) {
    if (i) abort();
    *n = 64;
    return "existing.save";
}
bool SteamAPI_ISteamRemoteStorage_FileExists(void *p, const char *name) {
    return stored || getenv("PEN_TEST_EXISTS");
}
bool SteamAPI_ISteamRemoteStorage_FileWrite(void *p, const char *name, const void *buf, int n) {
    if (p != cloud || strcmp(name, "pen-cloud-check.txt") || n <= 0 || n > sizeof(cloud)) abort();
    record("write probe");
    memcpy(cloud, buf, n);
    stored = n;
    return true;
}
int SteamAPI_ISteamRemoteStorage_FileRead(void *p, const char *name, void *buf, int n) {
    if (n < stored) abort();
    record("read probe");
    memcpy(buf, cloud, stored);
    return getenv("PEN_TEST_SHORT") ? 0 : stored;
}
bool SteamAPI_ISteamRemoteStorage_FileDelete(void *p, const char *name) {
    record("delete probe");
    stored = 0;
    return true;
}

bool SteamAPI_ISteamUserStats_SetAchievement(void *p, const char *name) {
    if (p != &score || strcmp(name, "A")) return false;
    unlocked = true;
    return true;
}
bool SteamAPI_ISteamUserStats_ClearAchievement(void *p, const char *name) {
    if (p != &score || strcmp(name, "A")) return false;
    unlocked = false;
    return true;
}
bool SteamAPI_ISteamUserStats_SetStatInt32(void *p, const char *name, int32_t n) {
    if (p != &score || strcmp(name, "score")) return false;
    score = n;
    return true;
}
bool SteamAPI_ISteamUserStats_GetStatInt32(void *p, const char *name, int32_t *n) {
    if (p != &score || strcmp(name, "score")) return false;
    *n = score;
    return true;
}
bool SteamAPI_ISteamUserStats_SetStatFloat(void *p, const char *name, float n) {
    if (p != &score || strcmp(name, "speed")) return false;
    speed = n;
    return true;
}
bool SteamAPI_ISteamUserStats_GetStatFloat(void *p, const char *name, float *n) {
    if (p != &score || strcmp(name, "speed")) return false;
    *n = speed;
    return true;
}
bool SteamAPI_ISteamUserStats_StoreStats(void *p) {
    record("store");
    return true;
}
bool SteamAPI_ISteamFriends_SetRichPresence(void *p, const char *key, const char *value) {
    return p == &speed && !strcmp(key, "λ🙂") && !strcmp(value, "東京");
}
void SteamAPI_ISteamFriends_ClearRichPresence(void *p) { record("clear"); }

// The SDK packs action data at byte alignment on each platform.
#pragma pack(push, 1)
struct analog { int mode; float x, y; bool active; };
struct digital { bool held, active; };
#pragma pack(pop)
static int frame;
static uint64_t active_set;
void *SteamAPI_SteamInput_v006(void) { return &frame; }
bool SteamAPI_ISteamInput_Init(void *p, bool manual) { return p == &frame && !manual; }
bool SteamAPI_ISteamInput_Shutdown(void *p) { record("input shutdown"); return true; }
bool SteamAPI_ISteamInput_SetInputActionManifestFilePath(void *p, const char *path) {
    return true;
}
void SteamAPI_ISteamInput_RunFrame(void *p, bool reserved) { ++frame; }
int SteamAPI_ISteamInput_GetConnectedControllers(void *p, uint64_t *handles) {
    handles[0] = 77;
    handles[1] = 99;
    return frame < 3 ? 2 : 0;
}
uint64_t SteamAPI_ISteamInput_GetActionSetHandle(void *p, const char *name) {
    return !strcmp(name, "Play") ? 123 : 0;
}
void SteamAPI_ISteamInput_ActivateActionSet(void *p, uint64_t pad, uint64_t set) {
    active_set = set;
}
uint64_t SteamAPI_ISteamInput_GetDigitalActionHandle(void *p, const char *name) {
    return !strcmp(name, "Jump") ? 10 : 0;
}
uint64_t SteamAPI_ISteamInput_GetAnalogActionHandle(void *p, const char *name) {
    return !strcmp(name, "Move") ? 11 : 0;
}
struct digital SteamAPI_ISteamInput_GetDigitalActionData(void *p, uint64_t pad, uint64_t action) {
    return (struct digital){pad == 99, active_set == 123 && action == 10};
}
struct analog SteamAPI_ISteamInput_GetAnalogActionData(void *p, uint64_t pad, uint64_t action) {
    return (struct analog){6, pad == 77 ? 0.625f : -0.5f, pad == 99 ? -0.75f : 0.5f,
                           active_set == 123 && action == 11};
}
int SteamAPI_ISteamInput_GetDigitalActionOrigins(void *p, uint64_t pad, uint64_t set,
                                                uint64_t action, int *out) {
    *out = 5;
    return pad == 77 && set == 123 && action == 10;
}
int SteamAPI_ISteamInput_GetAnalogActionOrigins(void *p, uint64_t pad, uint64_t set,
                                               uint64_t action, int *out) {
    *out = 6;
    return pad == 77 && set == 123 && action == 11;
}
const char *SteamAPI_ISteamInput_GetGlyphForActionOrigin_Legacy(void *p, int origin) {
    return origin == 5 ? "A.png" : "軸.png";
}
bool SteamAPI_ISteamInput_ShowBindingPanel(void *p, uint64_t pad) { return pad == 77; }

// Use the Steamworks callback records with their SDK packing. Windows
// uses the default 8-byte layout and Linux and macOS use 4-byte packing.
#ifndef _WIN32
#pragma pack(push, 4)
#endif
struct create_result { int result; uint64_t item; bool agreement; };
struct submit_result { int result; bool agreement; uint64_t item; };
struct subscription_result { int result; uint64_t item; };
#ifndef _WIN32
#pragma pack(pop)
#endif
// Complete subscriptions and publishes on the next poll, including
// the second step of creation.
#define ITEM (UINT64_MAX - 1)
static struct pending { uint64_t call; int id, size; uint64_t item; int ready; } calls[16];
static int sent, received;
static char staging[256];
static uint64_t updated;
static uint64_t schedule(int id, uint64_t item) {
    if (sent == 16) abort();
    int size = id == 3403 ? sizeof(struct create_result) :
               id == 3404 ? sizeof(struct submit_result) : sizeof(struct subscription_result);
    calls[sent] = (struct pending){sent+1, id, size, item, polls+1};
    return ++sent;
}
static bool next_call(struct callback *msg) {
    if (received >= sent || calls[received].ready > polls) return false;
    *msg = (struct callback){1, 703, (uint8_t *)&calls[received++], 16};
    callbacks = 2;
    return true;
}
bool SteamAPI_ManualDispatch_GetAPICallResult(int pipe, uint64_t call, void *out, int size,
                                             int expected, bool *failed) {
    struct pending p = calls[received-1];
    if (callbacks != 2 || p.call != call || p.id != expected || p.size != size) abort();
    *failed = false;
    int result = p.item == 404 ? 2 : 1;
    if (p.id == 3403) {
        struct create_result typed = {result, p.item, false};
        memcpy(out, &typed, sizeof typed);
    } else if (p.id == 3404) {
        struct submit_result typed = {result, p.item == ITEM, p.item};
        memcpy(out, &typed, sizeof typed);
    } else {
        struct subscription_result typed = {result, p.item};
        memcpy(out, &typed, sizeof typed);
    }
    return true;
}
void *SteamAPI_SteamUGC_v021(void) { return calls; }
void *SteamAPI_SteamUtils_v010(void) { return &sent; }
uint32_t SteamAPI_ISteamUtils_GetAppID(void *p) { return 123456789; }
uint32_t SteamAPI_ISteamUGC_GetNumSubscribedItems(void *p, bool disabled) { return 2; }
uint32_t SteamAPI_ISteamUGC_GetSubscribedItems(void *p, uint64_t *items, uint32_t count, bool disabled) {
    if (count < 2) abort();
    items[0] = ITEM;
    items[1] = 77;
    return 2;
}
uint32_t SteamAPI_ISteamUGC_GetItemState(void *p, uint64_t item) {
    return item == ITEM || item == 33 ? 4 : 0;
}
bool SteamAPI_ISteamUGC_GetItemInstallInfo(void *p, uint64_t id, uint64_t *size, char *path,
                                         uint32_t cap, uint32_t *stamp) {
    return snprintf(path, cap, "%s/%s", getenv("PEN_TEST_WORKSHOP"), id == ITEM ? "valid" : "bad") < cap;
}
bool SteamAPI_ISteamUGC_DownloadItem(void *p, uint64_t id, bool priority) {
    if (!priority || id != 77) abort();
    record("download");
    return true;
}
uint64_t SteamAPI_ISteamUGC_SubscribeItem(void *p, uint64_t id) { return schedule(1313, id); }
uint64_t SteamAPI_ISteamUGC_UnsubscribeItem(void *p, uint64_t id) { return schedule(1315, id); }
uint64_t SteamAPI_ISteamUGC_CreateItem(void *p, uint32_t app, int kind) {
    if (app != 123456789 || kind != 0) abort();
    record("create");
    return schedule(3403, ITEM);
}
uint64_t SteamAPI_ISteamUGC_StartItemUpdate(void *p, uint32_t app, uint64_t id) {
    updated = id;
    return 777;
}
bool SteamAPI_ISteamUGC_SetItemTitle(void *p, uint64_t update, const char *title) {
    return update == 777 && !strcmp(title, updated == ITEM ? "新" : "Level");
}
bool SteamAPI_ISteamUGC_SetItemContent(void *p, uint64_t update, const char *path) {
    record(path);
    snprintf(staging, sizeof staging, "%s/main.scene", path);
    return true;
}
bool SteamAPI_ISteamUGC_SetItemVisibility(void *p, uint64_t update, int visibility) {
    return visibility == (updated == ITEM ? 2 : 3);
}
struct tags { const char **names; int count; };
bool SteamAPI_ISteamUGC_SetItemTags(void *p, uint64_t update, const struct tags *tags, bool admin) {
    return tags->count == 1 && !strcmp(tags->names[0], "scene") && !admin;
}
uint64_t SteamAPI_ISteamUGC_SubmitItemUpdate(void *p, uint64_t update, const char *note) {
    FILE *f = fopen(staging, "rb");
    float lane = 0;
    if (!f || fseek(f, 20, SEEK_SET) || fread(&lane, 4, 1, f) != 1 || lane != 12.5f) abort();
    fclose(f);
    record("submit");
    return schedule(3404, updated);
}
