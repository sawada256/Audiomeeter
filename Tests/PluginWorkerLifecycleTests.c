// Worker process lifecycle against the real AMPluginWorker binary:
// - a worker whose parent is already gone exits instead of lingering as an orphan;
// - a worker whose parent dies later exits with it;
// - a worker with a live parent loads, renders and keeps running.
// Usage: plugin-worker-lifecycle <plugin-host build dir>
#include "VMNative.h"
#include <assert.h>
#include <errno.h>
#include <semaphore.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char** environ;
static char root[1024], worker[1200], plugin[1400];

typedef struct { void* handle; char directory[512], semaphore[64], config[600]; } Session;

static void session_open(Session* s, int index, pid_t parent) {
    snprintf(s->directory, sizeof s->directory, "%s/vmw-lifecycle-%d-%d", getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp", (int)getpid(), index);
    mkdir(s->directory, 0700);
    char shared[600], metadata[600];
    snprintf(shared, sizeof shared, "%s/audio", s->directory);
    snprintf(metadata, sizeof metadata, "%s/metadata.json", s->directory);
    snprintf(s->semaphore, sizeof s->semaphore, "/vmw-lc-%d-%d", (int)getpid(), index);
    sem_unlink(s->semaphore); unlink(shared);
    s->handle = vmw_open(shared, s->semaphore, 256, 48000);
    assert(s->handle);
    snprintf(s->config, sizeof s->config, "%s/config.json", s->directory);
    FILE* file = fopen(s->config, "w"); assert(file);
    fprintf(file, "{\"path\":\"%s\",\"identifier\":\"\",\"state\":\"\",\"rate\":48000,\"shared\":\"%s\",\"semaphore\":\"%s\",\"metadata\":\"%s\",\"parentPID\":%d}",
            plugin, shared, s->semaphore, metadata, (int)parent);
    fclose(file);
}
static void session_close(Session* s) {
    vmw_close(s->handle); sem_unlink(s->semaphore);
    char command[700]; snprintf(command, sizeof command, "rm -rf '%s'", s->directory); system(command);
}
static pid_t spawn_worker(const Session* s) {
    pid_t pid; char* argv[] = { worker, (char*)s->config, NULL };
    assert(posix_spawn(&pid, worker, NULL, NULL, argv, environ) == 0);
    return pid;
}
static int exited_within(pid_t pid, double seconds, int child) {
    for (int i = 0; i < (int)(seconds * 100); ++i) {
        if (child) { int status; if (waitpid(pid, &status, WNOHANG) == pid) return 1; }
        else if (kill(pid, 0) != 0 && errno == ESRCH) return 1;
        usleep(10000);
    }
    return 0;
}

int main(int argc, char** argv) {
    assert(argc == 2);
    snprintf(root, sizeof root, "%s", argv[1]);
    snprintf(worker, sizeof worker, "%s/AMPluginWorker.app/Contents/MacOS/AMPluginWorker", root);
    snprintf(plugin, sizeof plugin, "%s/VMTestGain_artefacts/Release/VST3/Audiomeeter Test Gain.vst3", root);

    // 1. Parent already gone: a reaped child's pid is guaranteed dead.
    pid_t dead = fork(); if (dead == 0) _exit(0);
    waitpid(dead, NULL, 0);
    Session orphan; session_open(&orphan, 1, dead);
    pid_t pid = spawn_worker(&orphan);
    assert(exited_within(pid, 5, 1) && "a worker whose parent is already gone must exit");
    session_close(&orphan);
    puts("Worker started after its parent died exits instead of lingering");

    // 2. Live parent: loads and renders.
    Session live; session_open(&live, 2, getpid());
    pid = spawn_worker(&live);
    for (int i = 0; i < 1500 && vmw_ready(live.handle) == 0; ++i) usleep(10000);
    assert(vmw_ready(live.handle) == 1);
    float audio[512];
    int wet = 0;
    for (int block = 0; block < 40; ++block) {
        for (int i = 0; i < 512; ++i) audio[i] = 0.5f;
        vmw_process(live.handle, audio, NULL, 256);
        if (audio[0] == 0.25f) ++wet; // test gain plugin defaults to 0.5
        usleep(5333);
    }
    assert(wet > 20 && vmw_fault(live.handle) == 0);
    // Snapshots rewrite metadata.json only when the plugin state changed (the app
    // re-reads and re-parses the file whenever its stamp changes).
    char metadataPath[600]; snprintf(metadataPath, sizeof metadataPath, "%s/metadata.json", live.directory);
    struct stat before, after;
    assert(stat(metadataPath, &before) == 0);
    uint64_t token = vmw_snapshot(live.handle);
    for (int i = 0; i < 300 && vmw_snapshot_ack(live.handle) < token; ++i) usleep(10000);
    assert(vmw_snapshot_ack(live.handle) >= token);
    assert(stat(metadataPath, &after) == 0 && after.st_ino == before.st_ino && "unchanged state must not rewrite metadata");
    assert(vmw_parameter_push(live.handle, 0, 1.0f));
    for (int block = 0; block < 8; ++block) { for (int i = 0; i < 512; ++i) audio[i] = 0.5f; vmw_process(live.handle, audio, NULL, 256); usleep(5333); }
    assert(audio[0] == 0.5f && "parameter push must reach the plugin");
    token = vmw_snapshot(live.handle);
    for (int i = 0; i < 300 && vmw_snapshot_ack(live.handle) < token; ++i) usleep(10000);
    assert(stat(metadataPath, &after) == 0 && after.st_ino != before.st_ino && "changed state must be written");
    puts("Snapshots write metadata only when the plugin state changed");
    // Resting in silence with the real worker: the first block with a signal is processed, nothing is late.
    vmw_set_rest_seconds(0.3);
    const uint64_t late = vmw_late(live.handle);
    for (int block = 0; block < 300; ++block) { memset(audio, 0, sizeof audio); vmw_process(live.handle, audio, NULL, 256); usleep(5333); }
    assert(vmw_resting(live.handle) && "a silent plugin must rest");
    assert(vmw_parameter_push(live.handle, 0, 0.5f));
    for (int block = 0; block < 2; ++block) { memset(audio, 0, sizeof audio); vmw_process(live.handle, audio, NULL, 256); usleep(5333); }
    assert(!vmw_resting(live.handle));
    for (int block = 0; block < 200; ++block) { memset(audio, 0, sizeof audio); vmw_process(live.handle, audio, NULL, 256); usleep(5333); }
    assert(vmw_resting(live.handle));
    for (int i = 0; i < 512; ++i) audio[i] = 0.5f;
    vmw_process(live.handle, audio, NULL, 256); usleep(5333);
    assert(audio[0] == 0 && !vmw_resting(live.handle));
    for (int i = 0; i < 512; ++i) audio[i] = 0.5f;
    vmw_process(live.handle, audio, NULL, 256);
    assert(audio[0] == 0.25f && audio[511] == 0.25f && "the block that ends the rest must be processed");
    assert(vmw_late(live.handle) <= late + 2 && vmw_fault(live.handle) == 0);
    vmw_set_rest_seconds(0);
    puts("A silent plugin rests and is back with the first block");
    kill(pid, SIGKILL); waitpid(pid, NULL, 0);
    session_close(&live);
    puts("Worker with a live parent loads and renders");

    // 3. Parent dies later: an intermediate process spawns the worker and exits.
    Session later; session_open(&later, 3, 0);
    int pipefd[2]; assert(pipe(pipefd) == 0);
    pid_t middle = fork();
    if (middle == 0) {
        close(pipefd[0]);
        FILE* file = fopen(later.config, "r+"); assert(file);
        char text[4096]; size_t length = fread(text, 1, sizeof text - 1, file); text[length] = 0;
        char* field = strstr(text, "\"parentPID\":"); assert(field);
        sprintf(field, "\"parentPID\":%d}", (int)getpid());
        rewind(file); fputs(text, file); ftruncate(fileno(file), (off_t)strlen(text)); fclose(file);
        pid_t child = spawn_worker(&later);
        write(pipefd[1], &child, sizeof child);
        for (int i = 0; i < 1500 && vmw_ready(later.handle) == 0; ++i) usleep(10000);
        _exit(vmw_ready(later.handle) == 1 ? 0 : 1);
    }
    close(pipefd[1]);
    pid_t grandchild = 0; assert(read(pipefd[0], &grandchild, sizeof grandchild) == sizeof grandchild);
    int status = 0; waitpid(middle, &status, 0);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0 && "worker must load under the intermediate parent");
    int gone = exited_within(grandchild, 5, 0);
    if (!gone) kill(grandchild, SIGKILL);
    assert(gone && "a worker must exit when its parent exits");
    session_close(&later);
    puts("Worker exits when its parent exits");
    return 0;
}
