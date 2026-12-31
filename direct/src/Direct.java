import android.net.LocalSocket;
import android.net.LocalSocketAddress;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Runs on the target next to scrcpy-server and passes its sockets on over plain
 * TCP. ADB lets each stream have one unanswered packet at a time, so on Wi-Fi a
 * frame often waits a full round trip; a TCP socket has no such pause.
 *
 * It prints "PORT TOKEN" for the controller, which reads that over ADB. A client
 * must send the token first and can only reach sockets named "scrcpy_...".
 * It ends when its ADB shell closes, or when nobody has been connected for a while.
 */
public final class Direct {
    private static final int TOKEN_BYTES = 32;
    private static final int IDLE_EXIT_MS = 20_000;
    private static final int HELLO_TIMEOUT_MS = 3_000;
    /** Small enough that a slow network makes the encoder wait instead of adding delay. */
    private static final int SEND_BUFFER = 256 * 1024;
    /** Marks packets as interactive video, which Wi-Fi sends ahead of bulk traffic. */
    private static final int TRAFFIC_CLASS = 0xB8;

    private static final AtomicInteger open = new AtomicInteger();

    public static void main(String[] args) throws Exception {
        final byte[] token = new byte[TOKEN_BYTES];
        new SecureRandom().nextBytes(token);
        ServerSocket server = new ServerSocket(0);
        StringBuilder hex = new StringBuilder();
        for (byte b : token) hex.append(String.format("%02x", b));
        System.out.println("DIRECT " + server.getLocalPort() + " " + hex);
        System.out.flush();
        if (args.length > 0) new java.io.File(args[0]).delete();

        Thread shell = new Thread(() -> {
            try {
                while (System.in.read() >= 0) { }
            } catch (IOException ignored) { }
            System.exit(0);
        });
        shell.setDaemon(true);
        shell.start();

        server.setSoTimeout(IDLE_EXIT_MS);
        while (true) {
            final Socket client;
            try {
                client = server.accept();
            } catch (java.net.SocketTimeoutException e) {
                if (open.get() == 0) System.exit(0);
                continue;
            }
            open.incrementAndGet();
            new Thread(() -> {
                try {
                    serve(client, token);
                } catch (IOException ignored) {
                } finally {
                    close(client);
                    open.decrementAndGet();
                }
            }).start();
        }
    }

    private static void serve(final Socket client, byte[] token) throws IOException {
        client.setTcpNoDelay(true);
        client.setSendBufferSize(SEND_BUFFER);
        client.setTrafficClass(TRAFFIC_CLASS);
        client.setSoTimeout(HELLO_TIMEOUT_MS);
        DataInputStream in = new DataInputStream(client.getInputStream());
        byte[] given = new byte[TOKEN_BYTES];
        in.readFully(given);
        if (!MessageDigest.isEqual(given, token)) return;
        byte[] nameBytes = new byte[in.readUnsignedByte()];
        in.readFully(nameBytes);
        String name = new String(nameBytes, "UTF-8");
        OutputStream out = client.getOutputStream();
        if (name.isEmpty()) {
            out.write(1);
            return;
        }
        if (!name.startsWith("scrcpy_")) return;
        final LocalSocket local = new LocalSocket();
        try {
            try {
                local.connect(new LocalSocketAddress(name));
            } catch (IOException e) {
                out.write(0);
                return;
            }
            out.write(1);
            client.setSoTimeout(0);
            Thread up = new Thread(() -> {
                urgent();
                try {
                    pipe(client.getInputStream(), local.getOutputStream());
                } catch (IOException ignored) { }
                close(client);
                shutdown(local);
            });
            up.start();
            urgent();
            pipe(local.getInputStream(), out);
        } finally {
            shutdown(local);
            close(client);
        }
    }

    private static void pipe(InputStream in, OutputStream out) throws IOException {
        byte[] buffer = new byte[128 * 1024];
        int n;
        while ((n = in.read(buffer)) >= 0) out.write(buffer, 0, n);
    }

    private static void urgent() {
        try {
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY);
        } catch (RuntimeException ignored) { }
    }

    private static void close(Socket s) {
        try { s.close(); } catch (IOException ignored) { }
    }

    private static void shutdown(LocalSocket s) {
        try { s.shutdownInput(); } catch (IOException ignored) { }
        try { s.shutdownOutput(); } catch (IOException ignored) { }
        try { s.close(); } catch (IOException ignored) { }
    }

    private Direct() { }
}
