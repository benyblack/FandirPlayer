package dev.fandir.player;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioDeviceInfo;
import android.media.AudioTrack;
import android.media.MediaCodec;
import android.media.MediaFormat;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.view.Surface;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.Iterator;

/** One session per tune. Listener methods run on the playback worker.
 * The application owns the Surface and audio focus. Close before changing
 * surfaces, then awaitStopped on a background thread before releasing it. */
public final class FandirPlayer implements AutoCloseable {
    static { System.loadLibrary("fandir"); }
    public enum AudioOutputMode { AUTO, STEREO, SURROUND }
    public enum State { OPENING, PLAYING, PAUSED, BUFFERING, RECOVERING, ENDED, FAILED, STOPPED }
    public interface Listener {
        void state(State state);
        default void track(int index, boolean subtitle, String language) {}
        default void cue(String text, long ptsUs, long durationUs) {}
        default void decoder(String name) {}
    }
    private static native long create();
    private static native int mix51(byte[] pcm, int channels, boolean boost);
    private static native int open(long ptr, String source, boolean live, long seekUs, int audio, int sub, int[] info);
    private static native byte[] read(long ptr, long[] metadata);
    private static native String track(long ptr, int index);
    private static native void cancel(long ptr);
    private static native void destroy(long ptr);
    private static native int retryDelay(int failures);
    private static native boolean hold(long ptr, long ahead, long queued, boolean empty, boolean full,
                                       boolean closed, long wallUs, long mediaUs);

    private final Surface surface;
    private final Listener listener;
    private final boolean muted, dialogueBoost, allowSurround;
    private volatile int decodedChannels, outputChannels;
    public int decodedChannels() { return decodedChannels; }
    public int outputChannels() { return outputChannels; }
    private Thread worker;
    private volatile boolean paused, stopped;
    private long handle;
    private volatile long videoFrames, pcmFrames, positionUs;
    private volatile int retries, holds, underruns;
    private String failedCodec;
    private static final class DecoderTimeout extends Exception {}
    public long videoFrames() { return videoFrames; }
    public long pcmFrames() { return pcmFrames; }
    public long positionUs() { return positionUs; }
    public int retries() { return retries; }
    public int rebuffers() { return holds; }
    /** AudioTrack starvation is distinct from an intentional live buffer hold. */
    public int audioUnderruns() { return underruns; }

    public FandirPlayer(Surface output, boolean muted, Listener listener) {
        this(output, muted, listener, AudioOutputMode.AUTO, false, null);
    }

    /** Supply the current output device, not an arbitrary attached device.
     * An unknown or stereo-only route always gets a local stereo mix. */
    public FandirPlayer(Surface output, boolean muted, Listener listener, AudioOutputMode mode,
                        boolean dialogueBoost, AudioDeviceInfo route) {
        this.dialogueBoost = dialogueBoost;
        this.allowSurround = supportsSurround(mode, route);
        this.surface = output;
        this.listener = listener;
        this.muted = muted;
    }

    private static boolean supportsSurround(AudioOutputMode mode, AudioDeviceInfo route) {
        if (mode == AudioOutputMode.STEREO || route == null || !route.isSink()) return false;
        int type = route.getType();
        if (mode == AudioOutputMode.AUTO && type != AudioDeviceInfo.TYPE_HDMI &&
            type != AudioDeviceInfo.TYPE_HDMI_ARC && type != AudioDeviceInfo.TYPE_HDMI_EARC &&
            type != AudioDeviceInfo.TYPE_USB_DEVICE) return false;
        int[] encodings = route.getEncodings();
        boolean pcm = encodings.length == 0;
        for (int format : encodings) if (format == AudioFormat.ENCODING_PCM_16BIT) pcm = true;
        if (pcm) for (int count : route.getChannelCounts()) if (count >= 6) return true;
        return false;
    }

    public void start(String source, boolean live) { start(source, live, 0, -1, -1); }

    /** Reopen at a desired position and track selection. -1 = default audio / no text. */
    public synchronized void start(String source, boolean live, long seekUs, int audio, int subtitle) {
        if (worker != null || stopped) throw new IllegalStateException("Session already used");
        if (seekUs < 0 || (live && seekUs != 0)) throw new IllegalArgumentException("Invalid seek");
        worker = new Thread(() -> run(source, live, seekUs, audio, subtitle), "Fandir playback");
        worker.start();
    }

    public void pause() { paused = true; }
    public void play() { paused = false; }

    public synchronized void close() {
        stopped = true;
        if (handle != 0) cancel(handle);
    }

    public void awaitStopped() throws InterruptedException {
        Thread t;
        synchronized (this) { t = worker; }
        if (t != null && t != Thread.currentThread()) t.join();
    }

    private void run(String source, boolean live, long seekUs, int audio, int subtitle) {
        int consecutive = 0;
        State terminal = State.FAILED;
        try {
            while (!stopped) {
                listener.state(retries == 0 ? State.OPENING : State.RECOVERING);
                synchronized (this) {
                    if (stopped) break;
                    handle = create();
                    if (handle == 0) break;
                }
                int status;
                long before = videoFrames;
                long start = System.nanoTime();
                try {
                    int[] info = new int[4];
                    status = open(handle, source, live, seekUs, audio, subtitle, info);
                    if (status == 0) {
                        for (int i = 0; i < info[3]; i++) {
                            String track = track(handle, i);
                            if (track != null) listener.track(i, track.startsWith("4:"), track.substring(2));
                        }
                        Output output = new Output();
                        try {
                            status = output.render(info, live, seekUs);
                        } catch (DecoderTimeout | MediaCodec.CodecException failure) {
                            if (failedCodec != null || videoFrames != before || output.codecName == null) throw failure;
                            failedCodec = output.codecName;
                            retries++;
                            continue;
                        }
                    }
                } finally {
                    synchronized (this) { destroy(handle); handle = 0; }
                }
                if (!live || !source.startsWith("http") || status == -1) {
                    if (status == 0 && videoFrames > before) terminal = State.ENDED;
                    break;
                }
                if (videoFrames - before >= 100 && System.nanoTime() - start > 30000000000L) consecutive = 0;
                int delay = retryDelay(consecutive++);
                if (delay < 0 || stopped) break;
                retries++;
                for (int i = 0; i < delay && !stopped; i += 10) Thread.sleep(10);
            }
        } catch (Exception failure) {
            // Do not expose a URL from a framework exception.
            terminal = State.FAILED;
        } finally {
            listener.state(stopped ? State.STOPPED : terminal);
        }
    }

    private static final class Packet {
        final long[] meta = new long[8];
        final byte[] data;
        Packet(long ptr) { data = read(ptr, meta); }
        long duration() { return meta[1] == 1 || meta[1] == 2 ? Math.max(0, meta[3]) : 0; }
    }

    // HEVC expects concatenated Annex B VPS, SPS and PPS in csd-0.
    private static ByteBuffer hevcConfiguration(byte[] packet) {
        ByteBuffer result = ByteBuffer.allocate(packet.length + 12);
        int start = -1, mask = 0;
        for (int i = 0; i <= packet.length; i++) {
            if (i < packet.length && (i < 2 || packet[i] != 1 || packet[i-1] != 0 || packet[i-2] != 0)) continue;
            int end = i == packet.length ? i : i - 2;
            while (end > 0 && packet[end - 1] == 0) end--;
            if (start >= 0 && end > start) {
                int type = ((packet[start] & 255) >> 1) & 63;
                if (type >= 32 && type <= 34 && (mask & (1 << (type - 32))) == 0) {
                    result.putInt(1).put(packet, start, end - start);
                    mask |= 1 << (type - 32);
                }
            }
            start = i + 1;
            if (mask == 7) { result.flip(); return result; }
        }
        return null;
    }

    private final class Output {
        private final ArrayDeque<Packet> queue = new ArrayDeque<>();
        private final MediaCodec.BufferInfo frame = new MediaCodec.BufferInfo();
        private int bytes;
        private long queued, delivered;
        private boolean full, closed;
        private volatile boolean done;
        private MediaCodec codec;
        private String codecName;
        private String alternativeDecoder(String mime, String exclude) {
            for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
                if (info.isEncoder() || info.getName().equals(exclude)) continue;
                for (String type : info.getSupportedTypes())
                    if (type.equals(mime)) return info.getName();
            }
            return null;
        }

        private MediaCodec decoder(String mime) throws Exception {
            if (failedCodec == null) return MediaCodec.createDecoderByType(mime);
            String next = alternativeDecoder(mime, failedCodec);
            if (next == null) throw new IllegalStateException("No alternative decoder");
            return MediaCodec.createByCodecName(next);
        }
        private AudioTrack audio;
        private long anchor = -1, clockStart, pauseStart, lastVideoEnd, floor;
        private long audioBase, audioStart, written, lastHead, headTime, mediaTime;
        private int rate;
        private boolean buffering, suspended, liveHEVC, hasAudio;
        private int lastUnderruns;
        private static final long AUDIO_LEAD_US = 280000;
        private State state;

        private void produce() {
            try {
                while (!done && !stopped) {
                    Packet p = new Packet(handle);
                    synchronized (queue) {
                        while (!done && !stopped && (queue.size() >= 256 || queued >= 1500000 ||
                                bytes + (p.data == null ? 0 : p.data.length) > 4194304)) {
                            full = true;
                            queue.wait(20);
                        }
                        full = false;
                        if (done || stopped) break;
                        queue.addLast(p);
                        if (p.data != null) bytes += p.data.length;
                        queued += p.duration();
                        delivered += p.duration();
                        if (p.data == null) break;
                    }
                }
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } finally { synchronized (queue) { closed = true; } }
        }

        private void state(State next) {
            if (next != state) { state = next; listener.state(next); }
        }

        private long clock() {
            if (anchor < 0) return floor;
            if (audio != null && written > 0) {
                long played = Integer.toUnsignedLong(audio.getPlaybackHeadPosition());
                long at = suspended ? pauseStart : System.nanoTime();
                if (played != lastHead) { lastHead = played; headTime = at; }
                if (played > 0) {
                    // Anchor the fallback clock at the last output sample. Returning
                    // to the original wall clock on starvation jumps video forward.
                    long elapsed = Math.max(0, (at - headTime) / 1000);
                    mediaTime = Math.max(mediaTime, audioBase + played * 1000000 / rate + elapsed);
                    return mediaTime;
                }
            }
            return anchor + ((suspended ? pauseStart : System.nanoTime()) - clockStart) / 1000;
        }

        private void suspend(boolean value) {
            if (value != suspended) {
                suspended = value;
                if (value) {
                    pauseStart = System.nanoTime();
                    if (audio != null) audio.pause();
                } else {
                    long duration = System.nanoTime() - pauseStart;
                    clockStart += duration;
                    headTime += duration;
                    if (audio != null) audio.play();
                }
            }
            if (paused) state(State.PAUSED);
            else if (buffering) state(State.BUFFERING);
            else if (anchor >= 0) state(State.PLAYING);
        }

        int render(int[] info, boolean live, long seekUs) throws Exception {
            floor = seekUs;
            hasAudio = info[2] != 0;
            Thread producer = new Thread(this::produce, "Fandir input");
            producer.start();
            long previous = System.nanoTime();
            try {
                while (!stopped) {
                    positionUs = clock();
                    Packet p;
                    synchronized (queue) {
                        long now = System.nanoTime();
                        boolean wait = live && !paused && anchor >= 0 && hold(handle, lastVideoEnd - positionUs,
                                queued, queue.isEmpty(), full, closed, (now - previous) / 1000, delivered);
                        previous = now;
                        delivered = 0;
                        if (paused) wait = buffering;
                        if (wait && !buffering) holds++;
                        buffering = wait;
                        p = paused || wait ? null : queue.pollFirst();
                        if (p != null) {
                            removed(p);
                        } else if (queue.isEmpty() && closed && !paused) return -1;
                    }
                    suspend(paused || buffering);
                    if (p == null) { Thread.sleep(5); continue; }
                    if (p.data == null) {
                        if (p.meta[0] == 0 && codec != null) {
                            send(null, 0);
                            long until = System.nanoTime() + 3000000000L;
                            while (!stopped && System.nanoTime() < until && !drain(10000)) {}
                        }
                        return (int)p.meta[0];
                    }
                    long pts = p.meta[2];
                    if (p.meta[1] == 4) {
                        listener.cue(new String(p.data, StandardCharsets.UTF_8), pts, p.meta[3]);
                    } else if (p.meta[1] == 3) {
                        if (anchor >= 0 && pts >= anchor - 30000) writeAudio(p);
                        hasAudio = true;
                    } else {
                        if (codec == null) {
                            if (p.meta[5] == 0) continue;
                            if (p.meta[6] != 0) return -1; // No field renderer on this adapter yet.
                            liveHEVC = live && p.meta[1] == 2;
                            String mime = p.meta[1] == 1 ? "video/avc" : "video/hevc";
                            codec = decoder(mime);
                            codecName = codec.getName();
                            listener.decoder(codecName);
                            MediaFormat f = MediaFormat.createVideoFormat(mime, info[0], info[1]);
                            f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 4194304);
                            if (p.meta[1] == 2) {
                                ByteBuffer config = hevcConfiguration(p.data);
                                if (config != null) f.setByteBuffer("csd-0", config);
                            }
                            codec.configure(f, surface, null, 0);
                            codec.start();
                        }
                        send(p.data, pts);
                        lastVideoEnd = Math.max(lastVideoEnd, pts + p.duration());
                        drain(0);
                    }
                }
                return 0;
            } finally {
                done = true;
                cancel(handle);
                producer.join();
                if (codec != null) codec.release();
                releaseAudio();
            }
        }

        private void send(byte[] data, long pts) throws Exception {
            // Limit a wedged first HEVC decoder, not the network or a decoder
            // already delivering frames. The retry still uses a different codec.
            boolean starting = liveHEVC && failedCodec == null && anchor < 0 && data != null;
            long until = System.nanoTime() + (starting ? 1250000000L : 5000000000L);
            while (!stopped) {
                int slot = codec.dequeueInputBuffer(5000);
                if (slot >= 0) {
                    if (data != null) codec.getInputBuffer(slot).put(data);
                    codec.queueInputBuffer(slot, 0, data == null ? 0 : data.length, pts,
                            data == null ? MediaCodec.BUFFER_FLAG_END_OF_STREAM : 0);
                    return;
                }
                drain(0);
                if (starting && anchor >= 0) {
                    starting = false;
                    until = System.nanoTime() + 5000000000L;
                }
                if (System.nanoTime() > until) {
                    if (!starting || alternativeDecoder("video/hevc", codecName) != null)
                        throw new DecoderTimeout();
                    // A device with only one decoder still gets the full budget.
                    starting = false;
                    until += 3750000000L;
                }
            }
        }

        private boolean drain(long timeout) throws Exception {
            int slot = codec.dequeueOutputBuffer(frame, timeout);
            if (slot < 0) return false;
            boolean eos = (frame.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
            long pts = frame.presentationTimeUs;
            boolean show = frame.size > 0 && pts >= floor;
            if (show) {
                if (anchor < 0) {
                    anchor = pts;
                    clockStart = System.nanoTime();
                    state(State.PLAYING);
                }
                if (pts - clock() > 3000000) throw new IllegalStateException("Video timeline gap");
                feedAudio(pts);
                while (!stopped && pts - clock() > 35000) {
                    Thread.sleep(3);
                    feedAudio(pts);
                }
                long delta = pts - clock();
                if (!stopped && delta > -150000) {
                    codec.releaseOutputBuffer(slot, System.nanoTime() + Math.max(0, delta) * 1000);
                    videoFrames++;
                    return eos;
                }
            }
            codec.releaseOutputBuffer(slot, false);
            return eos;
        }

        // Called with the queue lock held for both FIFO and audio removals.
        private void removed(Packet p) {
            if (p.data != null) bytes -= p.data.length;
            queued -= p.duration();
            queue.notifyAll();
        }

        // MPEG-TS often groups PCM behind a burst of video packets. Waiting
        // for the audio clock while the next PCM is in that queue starves it.
        // Pull only the earliest eligible PCM, leaving video and cues ordered.
        private void feedAudio(long pts) throws Exception {
            if (!hasAudio || suspended) return;
            while (!paused && !stopped && (audio == null ||
                    audioBase + written * 1000000L / rate < pts + AUDIO_LEAD_US)) {
                Packet next = null;
                synchronized (queue) {
                    Iterator<Packet> it = queue.iterator();
                    while (it.hasNext()) {
                        Packet candidate = it.next();
                        if (candidate.data == null) return;
                        if (candidate.meta[1] != 3) continue;
                        // Let the FIFO path change track format at the right boundary.
                        if (audio != null && (candidate.meta[4] != rate || candidate.meta[7] != decodedChannels)) return;
                        if (candidate.meta[2] > pts + AUDIO_LEAD_US) return;
                        next = candidate;
                        it.remove();
                        removed(next);
                        break;
                    }
                }
                if (next == null) return;
                // AudioTrack can block. Never hold the producer lock here.
                if (next.meta[2] >= anchor - 30000) writeAudio(next);
            }
        }

        private void sampleUnderruns() {
            int count = audio.getUnderrunCount();
            underruns += Math.max(0, count - lastUnderruns);
            lastUnderruns = count;
        }

        private void releaseAudio() {
            if (audio == null) return;
            sampleUnderruns();
            audio.release();
            audio = null;
            lastUnderruns = 0;
        }

        private AudioTrack startTrack(int channels) {
            int mask = channels == 6 ? AudioFormat.CHANNEL_OUT_5POINT1 : AudioFormat.CHANNEL_OUT_STEREO;
            int pcm = AudioFormat.ENCODING_PCM_16BIT;
            int minimum = AudioTrack.getMinBufferSize(rate, mask, pcm);
            if (minimum <= 0) throw new IllegalArgumentException("Unsupported PCM format");
            AudioTrack track = new AudioTrack.Builder()
                .setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                .setAudioFormat(new AudioFormat.Builder().setChannelMask(mask).setEncoding(pcm).setSampleRate(rate).build())
                .setBufferSizeInBytes(Math.max(rate * 3 / 4 * channels * 2, minimum)).build();
            try {
                if (track.getChannelCount() != channels) throw new IllegalStateException("PCM layout mismatch");
                track.setVolume(muted ? 0 : 1);
                track.play();
                return track;
            } catch (RuntimeException error) {
                track.release();
                throw error;
            }
        }

        private void writeAudio(Packet p) throws Exception {
            if (audio == null || rate != p.meta[4] || decodedChannels != p.meta[7]) {
                releaseAudio();
                rate = (int)p.meta[4];
                decodedChannels = (int)p.meta[7];
                if (decodedChannels == 6 && allowSurround) {
                    try { audio = startTrack(6); }
                    catch (IllegalArgumentException | IllegalStateException | UnsupportedOperationException rejected) {
                        // A TV may advertise six channels for encoded formats only.
                    }
                }
                if (audio == null) audio = startTrack(2);
                outputChannels = audio.getChannelCount();
                audioBase = p.meta[2];
                lastHead = written = 0;
            }
            int bytes = decodedChannels == 6 ? mix51(p.data, outputChannels, dialogueBoost) : p.data.length;
            int stride = outputChannels * 2;
            if (bytes <= 0 || bytes % stride != 0) throw new IllegalStateException("Invalid PCM packet");
            ByteBuffer data = ByteBuffer.wrap(p.data, 0, bytes);
            audioStart = System.nanoTime();
            while (!stopped && data.hasRemaining()) {
                int n = audio.write(data, data.remaining(), AudioTrack.WRITE_NON_BLOCKING);
                if (n < 0 || System.nanoTime() - audioStart > 2000000000L)
                    throw new IllegalStateException("Audio output stalled");
                if (n == 0) Thread.sleep(3);
                if (n % stride != 0) throw new IllegalStateException("Partial PCM frame");
                written += n / stride;
                pcmFrames += n / stride;
            }
            sampleUnderruns();
        }
    }
}
