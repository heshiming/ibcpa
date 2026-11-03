package ibcpa;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.math.BigInteger;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.Charset;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.security.spec.RSAPublicKeySpec;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import javax.crypto.Cipher;

/**
 * Logs a Client Portal Gateway in the way its own login page does: the SRP
 * handshake on /sso/Authenticator, the session key cookie that proves that
 * handshake to the rest of the site, then the form post to /sso/Dispatcher the
 * gateway itself watches for. IB stopped serving a password login, so this is
 * the only way in that does not need a browser, and the password never leaves
 * this program.
 *
 * Username and password arrive on stdin, one line each, so they stay out of the
 * process listing and out of the gateway log. The arithmetic follows the login
 * bundle shipped with the gateway call for call, since the server checks digests
 * taken over the hex text this class builds.
 *
 * Exit codes: 0 logged in, 1 credentials rejected, 2 second factor needed,
 * 3 could not tell (transport, parsing, or an endpoint that is not there).
 */
public final class IbcpLogin {
    private static final Charset LATIN1 = Charset.forName("ISO-8859-1");
    private static final String USER_AGENT = "IbcpLogin/1.0";

    /** Only used to wrap a random exponent before the server has sent its N. */
    private static final BigInteger DEFAULT_GROUP = new BigInteger(
            "d4c7f8a2b32c11b8fba9581ec4ba4f1b04215642ef7355e37c0fc0443ef756ea2c6b8eeb755a1c723027663caa265ef785"
            + "b8ff6a9b35227a52d86633dbdfca43", 16);

    private String baseUrl = "http://localhost:5000";
    private String loginType = "";
    private String loginService = "AM.LOGIN";
    private String username = "";
    private String password = "";
    private int timeoutMillis = 30000;
    private boolean debug;

    private final Map<String, String> cookies = new LinkedHashMap<String, String>();
    private final SecureRandom random = new SecureRandom();

    private String modulusHex = "";
    private String generatorHex = "2";
    private BigInteger modulus = DEFAULT_GROUP;
    private BigInteger generator = BigInteger.valueOf(2);
    private BigInteger multiplier = BigInteger.valueOf(3);

    public static void main(String[] args) {
        IbcpLogin login = new IbcpLogin();
        for (int i = 0; i < args.length; i++) {
            if ("--url".equals(args[i]) && i + 1 < args.length) {
                login.baseUrl = stripTrailingSlash(args[++i]);
            } else if ("--login-type".equals(args[i]) && i + 1 < args.length) {
                login.loginType = args[++i];
            } else if ("--timeout".equals(args[i]) && i + 1 < args.length) {
                login.timeoutMillis = Integer.parseInt(args[++i]) * 1000;
            } else if ("--debug".equals(args[i])) {
                login.debug = true;
            } else {
                System.out.println("usage: IbcpLogin [--url URL] [--login-type 1|2] [--timeout SECONDS]");
                System.out.println("       the username and the password are read from stdin");
                System.exit(3);
            }
        }

        byte[] user = readLine(System.in);
        byte[] secret = readLine(System.in);
        if (user == null || secret == null || user.length == 0 || secret.length == 0) {
            System.out.println("no username and password were given on stdin");
            System.exit(3);
        }
        login.username = new String(user, LATIN1);
        login.password = new String(secret, LATIN1);
        wipe(user);
        wipe(secret);

        try {
            System.exit(login.logIn());
        } catch (IOException e) {
            System.out.println("cannot reach " + login.baseUrl + ": " + e);
            System.exit(3);
        }
    }

    private int logIn() throws IOException {
        // The login page is what opens the SSO session the handshake runs in.
        Response page = send("GET", baseUrl + "/sso/Login?forwardTo=22&RL=1&ip2loc=US", null);
        if (page.status >= 400) {
            System.out.println("the login page answered HTTP " + page.status + bodyOf(page));
            return 3;
        }

        // A is g^a, and the same a has to carry through to the shared secret.
        BigInteger a = randomPrivate();
        String start = form("ACTION", "INIT", "USER", username, "A", pad(hex(pow(generator, a)), 8),
                "RESP_TYPE", "JSON", "LOGIN_TYPE", loginType);
        Response init = send("POST", baseUrl + "/sso/Authenticator", start);
        Json initBody = new Json(init.body);
        if (init.status >= 400 || initBody.has("error") || initBody.has("ERROR")) {
            System.out.println("the authenticator would not start the handshake (HTTP " + init.status + ")"
                    + bodyOf(init));
            return 3;
        }
        if (initBody.text("hash").toUpperCase().indexOf("SHA-1") < 0) {
            System.out.println("the authenticator asked for the hash " + initBody.text("hash")
                    + ", which this helper cannot do");
            return 3;
        }
        if ("true".equals(initBody.text("paper")) && "1".equals(loginType)) {
            System.out.println(username + " is a paper trading login, so \"Live Trading\" is refused");
            return 1;
        }

        modulusHex = initBody.text("N");
        generatorHex = initBody.text("g");
        modulus = new BigInteger(modulusHex, 16);
        generator = new BigInteger(generatorHex, 16);
        multiplier = multiplier(initBody.text("proto"));

        BigInteger publicA = pow(generator, a);
        BigInteger publicB = new BigInteger(initBody.text("B"), 16);
        String salt = initBody.text("s");

        BigInteger u = u(publicA, publicB);
        BigInteger x = deriveX(salt);
        String sessionKey = trim(hex(sha1Bytes(hexToBytes(hex(sharedSecret(publicB, x, u, a))))));
        BigInteger m1 = m1(salt, publicA, publicB, sessionKey);
        BigInteger expectedM2 = m2(publicA, m1, sessionKey);

        String proof = form("ACTION", "COMPLETEAUTH", "USER", username, "M1", pad(hex(m1), 8),
                "EKX", encryptKey(initBody.text("rsapub"), sessionKey),
                "RESP_TYPE", "JSON", "LOGIN_TYPE", loginType);
        Response complete = send("POST", baseUrl + "/sso/Authenticator", proof);
        Json completeBody = new Json(complete.body);
        if (complete.status >= 400 || completeBody.has("error") || completeBody.has("ERROR")) {
            System.out.println("the authenticator refused the password proof (HTTP " + complete.status + ")"
                    + bodyOf(complete));
            return complete.status == 401 || complete.status == 403 ? 3 : 1;
        }
        String serverM2 = completeBody.text("M2");
        if (serverM2.isEmpty() || "null".equals(serverM2)) {
            System.out.println("the authenticator sent no M2, so the password proof did not hold");
            return 1;
        }
        if (!new BigInteger(serverM2, 16).equals(expectedM2)) {
            System.out.println("the M2 from the server is not the M2 expected here, login did not complete");
            return 1;
        }
        if ("true".equals(completeBody.text("reached_max_login"))) {
            System.out.println(username + " is locked after too many failed logins");
            return 1;
        }
        List<String> secondFactors = completeBody.array("sftypes");
        if (!secondFactors.isEmpty()) {
            System.out.println(username + " wants a second factor (" + join(secondFactors)
                    + "), which this helper cannot supply");
            return 2;
        }
        System.out.println("the password proof was accepted for " + username);

        // The page ends by keeping the session key in a cookie, and the
        // dispatcher only hands out a session to a request that carries it.
        String sessionCookie = hex(sha1Bytes(hexToBytes(pad(hex(publicB), 2) + pad(sessionKey, 2))));
        for (String name : new String[] { "XYZAB", "XYZAB_" + loginService, "XYZAB_IBG.LOGIN" }) {
            storeCookie(baseUrl + "/sso/Login", name + "=" + sessionCookie + "; Path=/sso");
        }

        if (!postDispatcher()) {
            return 3;
        }

        for (int attempt = 0; attempt < 10; attempt++) {
            Response status = send("GET", baseUrl + "/v1/api/iserver/auth/status", null);
            if (status.status == 200 && "true".equals(new Json(status.body).flat("authenticated"))) {
                System.out.println("the gateway is authenticated at " + baseUrl);
                return 0;
            }
            sleep(2000);
        }
        System.out.println("login completed but the gateway never reported an authenticated session");
        return 3;
    }

    /**
     * The login page ends by posting its hidden form to Dispatcher, and that is
     * the call the gateway marks as a client login, so it has to be posted here too.
     */
    private boolean postDispatcher() throws IOException {
        Response dispatcher = send("POST", baseUrl + "/sso/Dispatcher",
                loginType.isEmpty() ? "" : form("loginType", loginType));
        if (dispatcher.status >= 400 || dispatcher.body.indexOf("succeeds") < 0) {
            System.out.println("the dispatcher answered HTTP " + dispatcher.status + bodyOf(dispatcher));
            return false;
        }
        // The dispatcher redirects on to the portal, and that chain ends in a
        // logout for anything that is not a browser, so it is left alone here.
        System.out.println("the dispatcher answered: " + dispatcher.body.trim());
        return true;
    }

    // SRP, in the same order and over the same strings as the login bundle.

    private BigInteger multiplier(String proto) {
        if ("3".equals(proto)) {
            return BigInteger.ONE;
        }
        if ("6".equals(proto)) {
            return BigInteger.valueOf(3);
        }
        return paddedHash(listOf(modulusHex, generatorHex), false);
    }

    /** 32 random bytes with the top bit set, so the exponent is 256 bits and under N. */
    private BigInteger randomPrivate() {
        byte[] seed = new byte[32];
        random.nextBytes(seed);
        seed[0] = (byte) (seed[0] | 0x80);
        BigInteger a = new BigInteger(1, seed);
        if (a.compareTo(modulus) >= 0) {
            a = a.mod(modulus.subtract(BigInteger.ONE));
        }
        return a.max(BigInteger.valueOf(2));
    }

    private BigInteger pow(BigInteger base, BigInteger exponent) {
        return base.modPow(exponent, modulus);
    }

    private BigInteger deriveX(String salt) {
        String credentials = hex(sha1Bytes((username + ":" + password).getBytes(LATIN1)));
        return new BigInteger(hex(sha1Bytes(hexToBytes(pad(salt, 2) + credentials))), 16);
    }

    private BigInteger u(BigInteger publicA, BigInteger publicB) {
        return paddedHash(listOf(pad(hex(publicA), 2), pad(hex(publicB), 2)), true);
    }

    private BigInteger sharedSecret(BigInteger publicB, BigInteger x, BigInteger u, BigInteger a) {
        BigInteger base = publicB.subtract(multiplier.multiply(pow(generator, x))).mod(modulus);
        return base.modPow(x.multiply(u).add(a), modulus);
    }

    private BigInteger m1(String salt, BigInteger publicA, BigInteger publicB, String sessionKey) {
        BigInteger modulusHash = paddedHash(listOf(modulusHex), true);
        BigInteger generatorHash = paddedHash(listOf(generatorHex), true);
        BigInteger nameHash = paddedHash(listOf(stringToHex(username)), true);
        return paddedHash(listOf(
                pad(hex(modulusHash.xor(generatorHash)), 2),
                pad(hex(nameHash), 8),
                pad(salt, 2),
                pad(hex(publicA), 2),
                pad(hex(publicB), 2),
                pad(sessionKey, 2)), true);
    }

    private BigInteger m2(BigInteger publicA, BigInteger proof, String sessionKey) {
        return paddedHash(listOf(pad(hex(publicA), 2), pad(hex(proof), 2), pad(sessionKey, 2)), true);
    }

    private BigInteger paddedHash(List<String> elements, boolean asGiven) {
        StringBuilder text = new StringBuilder();
        int width = (4 * modulusHex.length() + 7) >> 3;
        for (String element : elements) {
            text.append(asGiven ? element : zeros(width - element.length()) + element);
        }
        return new BigInteger(hex(sha1Bytes(hexToBytes(text.toString()))), 16).mod(modulus);
    }

    private String encryptKey(String rsaModulus, String sessionKey) {
        try {
            Cipher cipher = Cipher.getInstance("RSA/ECB/PKCS1Padding");
            cipher.init(Cipher.ENCRYPT_MODE, KeyFactory.getInstance("RSA").generatePublic(
                    new RSAPublicKeySpec(new BigInteger(rsaModulus, 16), BigInteger.valueOf(3))));
            return hex(cipher.doFinal(sessionKey.getBytes(LATIN1)));
        } catch (Exception e) {
            throw new IllegalStateException("the session key could not be encrypted: " + e, e);
        }
    }

    // HTTP with a cookie jar that ignores cookie domains: the gateway remaps the
    // upstream Set-Cookie lines, and a Domain of .ibkr.com would otherwise drop
    // the very session cookie the handshake has to carry back.

    private Response send(String method, String url, String body) throws IOException {
        HttpURLConnection connection = (HttpURLConnection) new URL(url).openConnection();
        connection.setRequestMethod(method);
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(timeoutMillis);
        connection.setReadTimeout(timeoutMillis);
        connection.setRequestProperty("User-Agent", USER_AGENT);
        connection.setRequestProperty("Accept", "application/json, text/plain, */*");
        String cookie = cookieHeader(url);
        if (!cookie.isEmpty()) {
            connection.setRequestProperty("Cookie", cookie);
        }
        if (body != null) {
            byte[] payload = body.getBytes(LATIN1);
            connection.setDoOutput(true);
            connection.setRequestProperty("Content-Type", "application/x-www-form-urlencoded");
            connection.setFixedLengthStreamingMode(payload.length);
            OutputStream out = connection.getOutputStream();
            out.write(payload);
            out.close();
        } else if ("POST".equals(method)) {
            connection.setFixedLengthStreamingMode(0);
        }

        if (debug) {
            trace(method + " " + url);
            if (!cookie.isEmpty()) {
                trace("  Cookie: " + cookie);
            }
            if (body != null && body.length() > 0) {
                trace("  body: " + clip(body));
            }
        }

        Response response = new Response(connection, url);
        if (debug) {
            trace("  -> HTTP " + response.status + " content-type " + response.header("Content-Type"));
            for (Map.Entry<String, String> header : response.setCookies.entrySet()) {
                trace("  -> Set-Cookie: " + header.getValue());
            }
            trace("  -> body: " + clip(response.body));
        }
        connection.disconnect();
        return response;
    }

    private void storeCookie(String url, String setCookie) {
        String[] parts = setCookie.split(";");
        int split = parts[0].indexOf('=');
        if (split <= 0) {
            return;
        }
        String name = parts[0].substring(0, split).trim();
        String value = parts[0].substring(split + 1).trim();
        String path = parentOf(url);
        for (int i = 1; i < parts.length; i++) {
            String attribute = parts[i].trim();
            if (attribute.toLowerCase().startsWith("path=")) {
                path = attribute.substring(5).trim();
            }
        }
        if (value.isEmpty()) {
            cookies.remove(name);
        } else {
            cookies.put(name, name + "=" + value + "\u0000" + path);
        }
    }

    private String cookieHeader(String url) {
        String path = pathOf(url);
        StringBuilder out = new StringBuilder();
        for (String stored : cookies.values()) {
            int at = stored.lastIndexOf('\u0000');
            if (path.startsWith(stored.substring(at + 1))) {
                if (out.length() > 0) {
                    out.append("; ");
                }
                out.append(stored, 0, at);
            }
        }
        return out.toString();
    }

    private static String pathOf(String url) {
        int at = url.indexOf('/', url.indexOf("//") + 2);
        return at < 0 ? "/" : url.substring(at);
    }

    private static String parentOf(String url) {
        String path = pathOf(url);
        int at = path.lastIndexOf('/');
        return at <= 0 ? "/" : path.substring(0, at + 1);
    }

    private static String form(String... nameValues) {
        StringBuilder out = new StringBuilder();
        try {
            for (int i = 0; i + 1 < nameValues.length; i += 2) {
                if (nameValues[i + 1].isEmpty()) {
                    continue;
                }
                if (out.length() > 0) {
                    out.append('&');
                }
                out.append(URLEncoder.encode(nameValues[i], "UTF-8"))
                        .append('=').append(URLEncoder.encode(nameValues[i + 1], "UTF-8"));
            }
        } catch (IOException e) {
            throw new IllegalStateException(e);
        }
        return out.toString();
    }

    private static String stringToHex(String text) {
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < text.length(); i++) {
            String digits = Integer.toHexString(text.charAt(i));
            out.append(digits.length() == 1 ? "0" + digits : digits);
        }
        return out.toString();
    }

    private static byte[] sha1Bytes(byte[] input) {
        try {
            return MessageDigest.getInstance("SHA-1").digest(input);
        } catch (Exception e) {
            throw new IllegalStateException("SHA-1 is missing: " + e, e);
        }
    }

    /** Reads hex text as bytes the way the bundle does: a lone first digit is a byte. */
    private static byte[] hexToBytes(String text) {
        byte[] bytes = new byte[(text.length() + 1) / 2];
        int at = 0;
        int i = 0;
        if (text.length() % 2 == 1) {
            bytes[at++] = (byte) Integer.parseInt(text.substring(0, 1), 16);
            i = 1;
        }
        for (; i < text.length(); i += 2) {
            bytes[at++] = (byte) Integer.parseInt(text.substring(i, i + 2), 16);
        }
        return bytes;
    }

    private static String hex(byte[] bytes) {
        StringBuilder out = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            out.append(Character.forDigit((b >> 4) & 0xf, 16)).append(Character.forDigit(b & 0xf, 16));
        }
        return out.toString();
    }

    private static String hex(BigInteger value) {
        return value.toString(16);
    }

    /** Pads hex text up to a multiple of width digits, as the bundle's pad() does. */
    private static String pad(String text, int width) {
        if (text.isEmpty()) {
            return text;
        }
        int missing = width - text.length() % width;
        return missing == width ? text : zeros(missing) + text;
    }

    private static String zeros(int count) {
        StringBuilder out = new StringBuilder(Math.max(count, 0));
        for (int i = 0; i < count; i++) {
            out.append('0');
        }
        return out.toString();
    }

    private static String trim(String text) {
        int at = 0;
        while (at < text.length() - 1 && text.charAt(at) == '0') {
            at++;
        }
        return text.substring(at);
    }

    private static List<String> listOf(String... values) {
        List<String> out = new ArrayList<String>();
        for (String value : values) {
            out.add(value);
        }
        return out;
    }

    private static String join(List<String> values) {
        StringBuilder out = new StringBuilder();
        for (String value : values) {
            out.append(out.length() == 0 ? "" : ",").append(value);
        }
        return out.toString();
    }

    private static String bodyOf(Response response) {
        String body = response.body.trim();
        if (body.isEmpty()) {
            return ": no body";
        }
        return ": " + (body.length() > 400 ? body.substring(0, 400) + "..." : body);
    }

    private static void trace(String line) {
        System.err.println(line);
    }

    private static String clip(String text) {
        String flat = text.replaceAll("\\s+", " ").trim();
        return flat.length() > 300 ? flat.substring(0, 300) + "..." : flat;
    }

    private static String stripTrailingSlash(String url) {
        return url.endsWith("/") ? url.substring(0, url.length() - 1) : url;
    }

    private static byte[] readAll(InputStream stream) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buffer = new byte[4096];
        int read;
        while ((read = stream.read(buffer)) > 0) {
            out.write(buffer, 0, read);
        }
        stream.close();
        return out.toByteArray();
    }

    private static byte[] readLine(InputStream in) {
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            int b;
            while ((b = in.read()) >= 0) {
                if (b == '\n') {
                    return out.toByteArray();
                }
                if (b != '\r') {
                    out.write(b);
                }
            }
            return out.size() == 0 ? null : out.toByteArray();
        } catch (IOException e) {
            return null;
        }
    }

    private static void wipe(byte[] bytes) {
        for (int i = 0; i < bytes.length; i++) {
            bytes[i] = 0;
        }
    }

    private static void sleep(int millis) {
        try {
            Thread.sleep(millis);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private final class Response {
        private final int status;
        private final String body;
        private final Map<String, String> headers = new LinkedHashMap<String, String>();
        private final Map<String, String> setCookies = new LinkedHashMap<String, String>();

        Response(HttpURLConnection connection, String url) throws IOException {
            status = connection.getResponseCode();
            InputStream stream = status >= 400 ? connection.getErrorStream() : connection.getInputStream();
            body = stream == null ? "" : new String(readAll(stream), LATIN1);
            for (Map.Entry<String, List<String>> header : connection.getHeaderFields().entrySet()) {
                if (header.getKey() == null || header.getValue() == null) {
                    continue;
                }
                for (String value : header.getValue()) {
                    if ("Set-Cookie".equalsIgnoreCase(header.getKey())) {
                        setCookies.put(setCookies.size() + "", value);
                        storeCookie(url, value);
                    } else if (!headers.containsKey(header.getKey().toLowerCase())) {
                        headers.put(header.getKey().toLowerCase(), value);
                    }
                }
            }
        }

        String header(String name) {
            return headers.get(name.toLowerCase());
        }
    }

    /** Reads the flat JSON object the authenticator answers with, without a library. */
    private static final class Json {
        private final String text;

        Json(String text) {
            this.text = text == null ? "" : text;
        }

        boolean has(String name) {
            return keyAt(name) >= 0;
        }

        String text(String name) {
            String value = flat(name);
            return value.startsWith("\"") && value.length() > 1 ? value.substring(1, value.length() - 1) : value;
        }

        /** The raw value after a key, empty when the key is absent. */
        String flat(String name) {
            int at = keyAt(name);
            if (at < 0) {
                return "";
            }
            int value = text.indexOf(':', at + name.length() + 2) + 1;
            while (value < text.length() && Character.isWhitespace(text.charAt(value))) {
                value++;
            }
            if (value >= text.length()) {
                return "";
            }
            char first = text.charAt(value);
            if (first == '"' || first == '[' || first == '{') {
                return text.substring(value, endOfValue(value) + 1);
            }
            int end = value;
            while (end < text.length() && ",}]".indexOf(text.charAt(end)) < 0) {
                end++;
            }
            return text.substring(value, end).trim();
        }

        List<String> array(String name) {
            List<String> out = new ArrayList<String>();
            String value = flat(name);
            if (!value.startsWith("[")) {
                return out;
            }
            for (String item : value.substring(1, value.length() - 1).split(",")) {
                String trimmed = item.trim().replaceAll("^\"|\"$", "");
                if (!trimmed.isEmpty()) {
                    out.add(trimmed);
                }
            }
            return out;
        }

        private int keyAt(String name) {
            String quoted = "\"" + name + "\"";
            int at = -1;
            while ((at = text.indexOf(quoted, at + 1)) >= 0) {
                int after = at + quoted.length();
                while (after < text.length() && Character.isWhitespace(text.charAt(after))) {
                    after++;
                }
                boolean keyed = after < text.length() && text.charAt(after) == ':'
                        && (at == 0 || !Character.isLetterOrDigit(text.charAt(at - 1)));
                if (keyed) {
                    return at;
                }
            }
            return -1;
        }

        private int endOfValue(int value) {
            char first = text.charAt(value);
            if (first == '"') {
                for (int i = value + 1; i < text.length(); i++) {
                    if (text.charAt(i) == '"' && text.charAt(i - 1) != '\\') {
                        return i;
                    }
                }
                return text.length() - 1;
            }
            int depth = 0;
            boolean inString = false;
            for (int i = value; i < text.length(); i++) {
                char c = text.charAt(i);
                if (inString) {
                    if (c == '"' && text.charAt(i - 1) != '\\') {
                        inString = false;
                    }
                } else if (c == '"') {
                    inString = true;
                } else if (c == '[' || c == '{') {
                    depth++;
                } else if (c == ']' || c == '}') {
                    depth--;
                    if (depth == 0) {
                        return i;
                    }
                }
            }
            return text.length() - 1;
        }
    }
}
