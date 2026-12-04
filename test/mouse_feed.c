/* Loaded into the benchmark's private GUI only. The producer never calls
   UI functions or changes the system pointer. SDL_PushEvent is thread-safe. */
#include <SDL3/SDL.h>
#include <pthread.h>
#include <stdio.h>

static void *feed(void *unused) {
    (void)unused;
    int kind, window, x, y, spacing_ns;
    Uint64 deadline = 0;
    while (scanf("%d%d%d%d%d", &kind, &window, &x, &y, &spacing_ns) == 5) {
        if (spacing_ns > 0) {
            Uint64 now = SDL_GetTicksNS();
            deadline = (deadline ? deadline : now) + (Uint64)spacing_ns;
            if (deadline > now) SDL_DelayNS(deadline - now);
        } else deadline = 0;
        SDL_Event e = {0};
        if (kind == 0) {
            e.type = SDL_EVENT_MOUSE_MOTION;
            e.motion.windowID = window;
            e.motion.x = (float)x;
            e.motion.y = (float)y;
        } else {
            e.type = kind == 1 ? SDL_EVENT_MOUSE_BUTTON_DOWN : SDL_EVENT_MOUSE_BUTTON_UP;
            e.button.windowID = window;
            e.button.button = SDL_BUTTON_LEFT;
            e.button.clicks = 1;
            e.button.down = kind == 1;
            e.button.x = (float)x;
            e.button.y = (float)y;
        }
        e.common.timestamp = SDL_GetTicksNS();
        if (!SDL_PushEvent(&e)) {
            fprintf(stderr, "mouse_feed: %s\n", SDL_GetError());
            break;
        }
    }
    return NULL;
}

__attribute__((constructor)) static void start_feed(void) {
    pthread_t worker;
    if (pthread_create(&worker, NULL, feed, NULL) == 0) pthread_detach(worker);
}
