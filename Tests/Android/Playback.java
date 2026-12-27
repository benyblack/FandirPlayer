import android.graphics.ImageFormat;
import android.media.Image;
import android.media.ImageReader;
import android.os.Handler;
import android.os.HandlerThread;
import dev.fandir.player.FandirPlayer;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

public class Playback {
    public static void main(String[] args) throws Exception {
        HandlerThread thread = new HandlerThread("frames");
        thread.start();
        try {
            for (String file : args) {
                boolean surround = file.endsWith("/eac3.mkv");
                if (surround) {
                    for (FandirPlayer.AudioOutputMode mode : FandirPlayer.AudioOutputMode.values()) {
                        play(file, thread, mode, true);
                    }
                } else {
                    play(file, thread, FandirPlayer.AudioOutputMode.AUTO, false);
                }
            }
        } finally {
            thread.quitSafely();
            thread.join();
        }
        // app_process keeps Binder threads alive even after main returns.
        System.exit(0);
    }

    private static void play(String file, HandlerThread thread, FandirPlayer.AudioOutputMode mode,
                             boolean surround) throws Exception {
        try (ImageReader sink = ImageReader.newInstance(640, 360, ImageFormat.PRIVATE, 4)) {
            AtomicInteger images = new AtomicInteger();
            AtomicReference<FandirPlayer.State> state = new AtomicReference<>();
            sink.setOnImageAvailableListener(reader -> {
                try (Image image = reader.acquireLatestImage()) {
                    if (image != null) images.incrementAndGet();
                }
            }, new Handler(thread.getLooper()));
            FandirPlayer.Listener listener = new FandirPlayer.Listener() {
                public void state(FandirPlayer.State s) { state.set(s); }
                public void decoder(String name) { System.out.println("Decoder " + name); }
            };
            try (FandirPlayer player = new FandirPlayer(sink.getSurface(), true, listener, mode,
                    mode == FandirPlayer.AudioOutputMode.STEREO, null)) {
                long start = System.nanoTime();
                player.start(file, file.endsWith(".ts"));
                long until = System.nanoTime() + 20000000000L;
                while (System.nanoTime() < until && state.get() != FandirPlayer.State.ENDED &&
                       state.get() != FandirPlayer.State.FAILED) Thread.sleep(50);
                long elapsedMs = (System.nanoTime() - start) / 1000000L;
                System.out.println(state.get() + " images=" + images + " video=" + player.videoFrames()
                    + " pcm=" + player.pcmFrames() + " holds=" + player.rebuffers()
                    + " underruns=" + player.audioUnderruns() + " elapsedMs=" + elapsedMs
                    + " mode=" + mode + " decoded=" + player.decodedChannels() + " output=" + player.outputChannels());
                if (state.get() != FandirPlayer.State.ENDED || images.get() < (surround ? 50 : 165)
                        || player.pcmFrames() < (surround ? 85000 : 230000) || player.outputChannels() != 2
                        || player.decodedChannels() != (surround ? 6 : 2))
                    throw new AssertionError("Playback failed");
                // A stalled audio clock can eventually drain every frame with no reported hold.
                if (file.endsWith("/grouped.ts") && (images.get() < 280 || player.pcmFrames() < 440000
                        || elapsedMs > 12000 || player.audioUnderruns() > 3))
                    throw new AssertionError("Grouped AAC did not sustain real-time playback");
                player.awaitStopped();
            }
        }
    }
}
