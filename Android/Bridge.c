#include "CFandir.h"
#include <jni.h>
#include <stdlib.h>
#include <stdio.h>

// Lifetime belongs to a single Java session. Only cancel can overlap a read.
// Queue policy is touched solely by the rendering worker.
typedef struct {
    FPReader *reader;
    FPBufferPolicy policy;
} Session;

#define FN(name) Java_dev_fandir_player_FandirPlayer_##name
#define SESSION ((Session *)(intptr_t)handle)
#define UNUSED __attribute__((unused))

JNIEXPORT jlong JNICALL FN(create)(JNIEnv *env UNUSED, jclass type UNUSED) {
    Session *s = calloc(1, sizeof(*s));
    if (s && !(s->reader = fp_create())) { free(s); return 0; }
    if (s) fp_enable_surround(s->reader);
    return (jlong)(intptr_t)s;
}

JNIEXPORT jint JNICALL FN(open)(JNIEnv *env, jclass type UNUSED, jlong handle, jstring url,
                               jboolean live, jlong seek, jint audio, jint subtitle, jintArray info) {
    FPReader *r = SESSION->reader;
    const char *path = (*env)->GetStringUTFChars(env, url, NULL);
    if (!path) return -1;
    int status = live ? fp_open_live(r, path) : fp_open(r, path);
    (*env)->ReleaseStringUTFChars(env, url, path);
    if (status < 0) return fp_retryable(r) ? -2 : -1;
    if (fp_select(r, audio < 0 ? fp_audio_index(r) : audio, subtitle) < 0 ||
        (seek > 0 && fp_seek(r, seek) < 0)) return -1;
    jint out[] = {fp_video_width(r), fp_video_height(r), fp_has_audio(r), fp_stream_count(r)};
    (*env)->SetIntArrayRegion(env, info, 0, 4, out);
    return 0;
}

JNIEXPORT jbyteArray JNICALL FN(read)(JNIEnv *env, jclass type UNUSED, jlong handle, jlongArray meta) {
    FPReader *r = SESSION->reader;
    FPSample s = {0};
    int rc = fp_read(r, &s);
    if (rc > 0 && (s.size <= 0 || s.size > 4194304)) rc = -1;
    jlong values[] = {rc < 0 ? (fp_retryable(r) ? -2 : -1) : rc, s.kind, s.pts_us,
                      s.duration_us, s.sample_rate, s.key_frame, s.interlaced, s.channels};
    (*env)->SetLongArrayRegion(env, meta, 0, 8, values);
    if (rc <= 0) return NULL;
    jbyteArray bytes = (*env)->NewByteArray(env, s.size);
    if (bytes) (*env)->SetByteArrayRegion(env, bytes, 0, s.size, (const jbyte *)s.data);
    return bytes;
}

// Each audio packet belongs to one renderer. Fold it in place after the
// AudioTrack accepts the selected layout and before the first write.
JNIEXPORT jint JNICALL FN(mix51)(JNIEnv *env, jclass type UNUSED, jbyteArray packet,
                                jint channels, jboolean boost) {
    jsize bytes = (*env)->GetArrayLength(env, packet);
    uint8_t *pcm = (*env)->GetPrimitiveArrayCritical(env, packet, NULL);
    if (!pcm) return -1;
    int count = fp_mix_51(pcm, bytes, pcm, bytes, channels, boost);
    (*env)->ReleasePrimitiveArrayCritical(env, packet, pcm, 0);
    return count;
}

JNIEXPORT jstring JNICALL FN(track)(JNIEnv *env, jclass type UNUSED, jlong handle, jint index) {
    FPReader *r = SESSION->reader;
    const char *lang = fp_language(r, index);
    if (!lang) return NULL;
    char out[32];
    snprintf(out, sizeof(out), "%d:%.24s", fp_track_kind(r, index), lang);
    return (*env)->NewStringUTF(env, out);
}

JNIEXPORT jint JNICALL FN(retryDelay)(JNIEnv *env UNUSED, jclass type UNUSED, jint failures) {
    return fp_retry_ms(failures);
}

JNIEXPORT jboolean JNICALL FN(hold)(JNIEnv *env UNUSED, jclass type UNUSED, jlong handle,
                                    jlong ahead, jlong queued, jboolean empty, jboolean full,
                                    jboolean closed, jlong elapsed, jlong delivered) {
    FPBufferPolicy *policy = &SESSION->policy;
    fp_delivery(policy, elapsed, delivered, full);
    return fp_hold(policy, 1, ahead, queued, empty, full, closed);
}

JNIEXPORT void JNICALL FN(cancel)(JNIEnv *env UNUSED, jclass type UNUSED, jlong handle) {
    fp_cancel(SESSION->reader);
}

JNIEXPORT void JNICALL FN(destroy)(JNIEnv *env UNUSED, jclass type UNUSED, jlong handle) {
    fp_destroy(SESSION->reader);
    free(SESSION);
}
