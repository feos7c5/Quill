//! Loopback über die WireGuard-App, für Installationen ohne „Quill Tunnel“ (der braucht einen bezahlten Account).
//!
//! WireGuard schickt mit `Quill-Loopback.conf` alles an `10.7.0.1` nach `127.0.0.1:51820`. Quill entschlüsselt
//! die Pakete, vertauscht Quelle und Ziel und schickt sie zurück. So erreicht Quill die Dienste dieses iPhones.

use std::net::{SocketAddr, UdpSocket};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use base64::Engine;
use boringtun::noise::{Tunn, TunnResult};
use boringtun::x25519::{PublicKey, StaticSecret};

use crate::{CoreError, CoreResult};

const ADDRESS: &str = "127.0.0.1:51820";
/// Die öffentlich bekannten Schlüssel von SideStore (em_proxy), damit ein WireGuard-Profil für alle diese Apps
/// reicht. Sie schützen nichts: Der Tunnel trägt nur Pakete dieses iPhones an sich selbst.
const SERVER_PRIVATE: &str = "UI+sCDEketXDq6vOAidLe0mYiHogMh1TA2zg3CqlxEA=";
const CLIENT_PUBLIC: &str = "ow01dGyrgRSrjln9bGb6fx0FwY5XKSVMTaoKQ2GDSkM=";
/// So lange wartet ein Lesevorgang; danach sind Stopp und Zeitgeber dran.
const TICK: Duration = Duration::from_millis(200);
/// Abstand zwischen Handshakes, die Quill selbst beginnt.
const HANDSHAKE_INTERVAL: Duration = Duration::from_secs(1);

struct Server {
    stop: Arc<AtomicBool>,
    thread: JoinHandle<()>,
}

static SERVER: Mutex<Option<Server>> = Mutex::new(None);

/// Startet die Gegenstelle, falls sie nicht schon läuft.
pub fn start() -> CoreResult<()> {
    let mut server = SERVER.lock().unwrap_or_else(|p| p.into_inner());
    if server.as_ref().is_some_and(|s| !s.thread.is_finished()) {
        return Ok(());
    }
    let socket = UdpSocket::bind(ADDRESS)
        .map_err(|e| {
            tracing::warn!("Loopback port not available: {e}");
            CoreError::new("Another app is using the loopback. Close SideStore, iLoader X or a-Shell and try again.")
        })?;
    *server = Some(spawn(socket)?);
    Ok(())
}

/// Beendet die Gegenstelle und gibt den Port für andere Apps frei.
pub fn stop() {
    let server = SERVER.lock().unwrap_or_else(|p| p.into_inner()).take();
    if let Some(server) = server {
        server.stop.store(true, Ordering::Relaxed);
        let _ = server.thread.join();
    }
}

fn spawn(socket: UdpSocket) -> CoreResult<Server> {
    let failed = |e| CoreError::with("The loopback could not be started.", e);
    socket.set_read_timeout(Some(TICK)).map_err(failed)?;
    let stop = Arc::new(AtomicBool::new(false));
    let flag = stop.clone();
    let thread = std::thread::Builder::new()
        .name("quill-loopback".into())
        .spawn(move || {
            // iOS macht Sockets beim Anhalten der App unbrauchbar; der nächste `start` öffnet dann einen neuen.
            if let Err(e) = serve(&socket, &flag) {
                tracing::warn!("Loopback ended: {e}");
            }
        })
        .map_err(failed)?;
    Ok(Server { stop, thread })
}

fn serve(socket: &UdpSocket, stop: &AtomicBool) -> std::io::Result<()> {
    let mut tunnel = Tunn::new(StaticSecret::from(key(SERVER_PRIVATE)), PublicKey::from(key(CLIENT_PUBLIC)), None, None, 0, None);
    let mut input = vec![0; 65_536];
    let mut output = vec![0; 65_536 + 64];
    let mut peer: Option<SocketAddr> = None;
    let mut last_handshake: Option<Instant> = None;
    let mut last_tick = Instant::now();

    while !stop.load(Ordering::Relaxed) {
        match socket.recv_from(&mut input) {
            Ok((size, from)) => {
                peer = Some(from);
                if !answer(&mut tunnel, socket, from, &input[..size], &mut output)
                    && last_handshake.is_none_or(|t| t.elapsed() > HANDSHAKE_INTERVAL)
                {
                    // WireGuard nutzt noch die Sitzung eines früheren Starts und würde erst nach 15 Sekunden neu
                    // verhandeln. Quill beginnt deshalb selbst.
                    last_handshake = Some(Instant::now());
                    if let TunnResult::WriteToNetwork(packet) = tunnel.format_handshake_initiation(&mut output, true) {
                        let _ = socket.send_to(packet, from);
                    }
                }
            }
            Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                | std::io::ErrorKind::Interrupted | std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionRefused) => {}
            Err(e) => return Err(e),
        }
        if last_tick.elapsed() >= TICK {
            last_tick = Instant::now();
            if let (TunnResult::WriteToNetwork(packet), Some(peer)) = (tunnel.update_timers(&mut output), peer) {
                let _ = socket.send_to(packet, peer);
            }
        }
    }
    Ok(())
}

/// Verarbeitet ein Paket von WireGuard. `false`, wenn es zu keiner Sitzung passt.
fn answer(tunnel: &mut Tunn, socket: &UdpSocket, from: SocketAddr, packet: &[u8], output: &mut [u8]) -> bool {
    let mut reply = None;
    match tunnel.decapsulate(None, packet, output) {
        TunnResult::WriteToNetwork(out) => {
            let _ = socket.send_to(out, from);
            // Weitere wartende Pakete abholen.
            while let TunnResult::WriteToNetwork(out) = tunnel.decapsulate(None, &[], output) {
                let _ = socket.send_to(out, from);
            }
        }
        TunnResult::WriteToTunnelV4(inner, _) => {
            reflect(inner);
            reply = Some(inner.to_vec());
        }
        TunnResult::WriteToTunnelV6(..) | TunnResult::Done => {}
        TunnResult::Err(_) => return false,
    }
    if let Some(reply) = reply
        && let TunnResult::WriteToNetwork(out) = tunnel.encapsulate(&reply, output)
    {
        let _ = socket.send_to(out, from);
    }
    true
}

/// Vertauscht Quelle (Byte 12–15) und Ziel (16–19) im IPv4-Kopf. Die Prüfsummen bleiben dabei gültig.
fn reflect(packet: &mut [u8]) {
    let (source, destination) = packet[12..20].split_at_mut(4);
    source.swap_with_slice(destination);
}

fn key(text: &str) -> [u8; 32] {
    base64::engine::general_purpose::STANDARD
        .decode(text)
        .ok()
        .and_then(|bytes| bytes.try_into().ok())
        .expect("32-byte key")
}

#[cfg(test)]
mod tests {
    use super::*;

    const CONFIG: &str = include_str!("../../Quill/Resources/Quill-Loopback.conf");

    fn value(name: &str) -> &'static str {
        CONFIG.lines().find_map(|l| l.strip_prefix(name)?.strip_prefix(" = ")).unwrap()
    }

    /// WireGuard mit den Schlüsseln aus der ausgelieferten Datei.
    struct Client {
        tunnel: Tunn,
        socket: UdpSocket,
    }

    impl Client {
        fn new(server: SocketAddr) -> Self {
            let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
            socket.set_read_timeout(Some(Duration::from_millis(300))).unwrap();
            socket.connect(server).unwrap();
            let tunnel = Tunn::new(StaticSecret::from(key(value("PrivateKey"))), PublicKey::from(key(value("PublicKey"))), None, None, 0, None);
            Self { tunnel, socket }
        }

        /// Schickt ein Paket und wartet auf das gespiegelte.
        fn roundtrip(&mut self, packet: &[u8], limit: Duration) -> Option<Vec<u8>> {
            let mut out = vec![0; 4096];
            let started = Instant::now();
            while started.elapsed() < limit {
                if let TunnResult::WriteToNetwork(p) = self.tunnel.encapsulate(packet, &mut out) {
                    self.socket.send(p).unwrap();
                }
                let mut input = vec![0; 4096];
                while let Ok(size) = self.socket.recv(&mut input) {
                    match self.tunnel.decapsulate(None, &input[..size], &mut out) {
                        TunnResult::WriteToNetwork(p) => {
                            self.socket.send(p).unwrap();
                            while let TunnResult::WriteToNetwork(p) = self.tunnel.decapsulate(None, &[], &mut out) {
                                self.socket.send(p).unwrap();
                            }
                        }
                        TunnResult::WriteToTunnelV4(p, _) => return Some(p.to_vec()),
                        _ => {}
                    }
                }
            }
            None
        }
    }

    fn ipv4(source: [u8; 4], destination: [u8; 4]) -> Vec<u8> {
        let mut packet = vec![0x45, 0, 0, 24, 0, 0, 0, 0, 64, 6, 0, 0];
        packet.extend(source);
        packet.extend(destination);
        packet.extend(b"ping");
        packet
    }

    fn end(server: Server) {
        server.stop.store(true, Ordering::Relaxed);
        server.thread.join().unwrap();
    }

    #[test]
    fn mirrors_packets_and_recovers_after_a_restart() {
        assert_eq!(value("Endpoint"), ADDRESS);
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        let address = socket.local_addr().unwrap();
        let server = spawn(socket).unwrap();
        let mut client = Client::new(address);
        let (packet, mirrored) = (ipv4([10, 7, 0, 10], [10, 7, 0, 1]), ipv4([10, 7, 0, 1], [10, 7, 0, 10]));
        assert_eq!(client.roundtrip(&packet, Duration::from_secs(3)), Some(mirrored.clone()));
        end(server);

        // Quill startet neu, WireGuard hält noch die alte Sitzung.
        let server = spawn(UdpSocket::bind(address).unwrap()).unwrap();
        assert_eq!(client.roundtrip(&packet, Duration::from_secs(3)), Some(mirrored));
        end(server);
    }
}
