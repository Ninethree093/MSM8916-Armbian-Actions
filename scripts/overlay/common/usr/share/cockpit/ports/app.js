// 端口页 —— 只读列出监听端口，不再提供"打开服务"的跳转
//
// 为什么去掉跳转：同一个端口可能是 http 也可能是 https，还可能是某个需要
// 路径前缀的面板（/ui、/admin），猜出来的链接点进去经常是 400/404 或者
// 证书错误，比不给链接更让人困惑。要开服务请到「应用」页。
//
// 数据来源三条命令（都通过 cockpit.spawn 直接 exec，不经 shell）：
//   ss -Htlnp   静态 TCP 监听
//   ss -Hulnp   UDP
//   docker ps   把映射端口关联到容器名
//
// 为什么用 ss 而不是 lsof/sshd：ss 属于 iproute2，镜像里本来就有（网络排查
// 必装），不需要额外依赖。-p 需要 root，所以 spawn 带 superuser: "try"。

(function () {
  "use strict";

  // 端口 → 已知服务名（只用于"用途"列，不生成任何链接）
  var KNOWN = {
    22:    "SSH",
    53:    "DNS",
    67:    "DHCP",
    80:    "HTTP",
    90:    "Cockpit",
    111:   "rpcbind",
    443:   "HTTPS",
    1883:  "MQTT",
    2049:  "NFS",
    2375:  "Docker API",
    2376:  "Docker API (TLS)",
    3000:  "SimAdmin",
    5000:  "常见 Web",
    5001:  "Dockge",
    5432:  "PostgreSQL",
    6379:  "Redis",
    7991:  "fn-knock",
    8000:  "常见 Web",
    8080:  "常见 Web",
    8081:  "FileBrowser",
    8082:  "qBittorrent",
    8083:  "Typecho",
    8384:  "Syncthing",
    8443:  "HTTPS 备用",
    8807:  "DPanel",
    8888:  "常见 Web",
    9000:  "常见 Web",
    9090:  "mihomo 控制/面板",
    9091:  "常见 Web",
    27017: "MongoDB"
  };

  var tbody = document.getElementById("rows");
  var summary = document.getElementById("summary");
  var errBox = document.getElementById("err");

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  // "0.0.0.0:22" / "[::]:22" / "127.0.0.1:8080" → { host, port }
  function splitAddr(s) {
    var i = s.lastIndexOf(":");
    if (i < 0) return null;
    var host = s.slice(0, i);
    var port = parseInt(s.slice(i + 1), 10);
    if (isNaN(port)) return null;
    if (host.charAt(0) === "[") host = host.slice(1, -1); // 去掉 IPv6 方括号
    return { host: host, port: port };
  }

  function parseUsers(line) {
    // users:(("sshd",pid=1,fd=3),("foo",pid=2,fd=4))
    var names = [];
    var re = /\(\("([^"]+)",pid=(\d+)/g;
    var m;
    while ((m = re.exec(line)) !== null) {
      names.push(m[1] + "/" + m[2]);
    }
    return names.join(", ");
  }

  function isLoopback(host) {
    return host === "127.0.0.1" || host === "::1" || host.indexOf("127.") === 0;
  }

  function parseSS(out, proto) {
    var rows = [];
    String(out || "").split("\n").forEach(function (line) {
      line = line.trim();
      if (!line) return;
      // State Recv-Q Send-Q Local Peer [users:(...)]
      var f = line.split(/\s+/);
      if (f.length < 5) return;
      var local = splitAddr(f[3]);
      if (!local) return;
      rows.push({
        proto: proto,
        port: local.port,
        addr: f[3],
        host: local.host,
        proc: parseUsers(line)
      });
    });
    return rows;
  }

  // docker ps 的 Ports 字段：0.0.0.0:8807->8080/tcp, :::8807->8080/tcp
  function parseDocker(out) {
    var map = {};
    String(out || "").split("\n").forEach(function (line) {
      if (!line.trim()) return;
      var tab = line.indexOf("\t");
      if (tab < 0) return;
      var name = line.slice(0, tab);
      var ports = line.slice(tab + 1);
      var re = /:(\d+)->/g;
      var m;
      while ((m = re.exec(ports)) !== null) {
        map[m[1]] = name;
      }
    });
    return map;
  }

  function buildRow(r, dockerMap) {
    var known = KNOWN[r.port] || "";
    var loop = isLoopback(r.host);
    var container = dockerMap[String(r.port)] || "";

    var nameCell = esc(known);
    if (container) {
      nameCell += (nameCell ? " " : "") + '<span class="tag">容器 ' + esc(container) + "</span>";
    }
    if (loop) {
      nameCell += ' <span class="tag">仅本机</span>';
    }

    return "<tr>" +
      '<td><span class="port">' + r.port + "</span></td>" +
      '<td class="c-proto">' + r.proto + "</td>" +
      '<td class="addr">' + esc(r.addr) + "</td>" +
      '<td class="proc">' + esc(r.proc || "—") + "</td>" +
      '<td class="name">' + nameCell + "</td>" +
      '<td class="c-act"><button class="copy" data-addr="' + esc(r.addr) + '" type="button">复制地址</button></td>' +
      "</tr>";
  }

  function render(tcp, udp, dockerOut) {
    var dockerMap = parseDocker(dockerOut);
    var rows = parseSS(tcp, "TCP").concat(parseSS(udp, "UDP"));

    // 同一个端口可能在 IPv4/IPv6 上各监听一次，合并显示成一条
    var merged = {};
    rows.forEach(function (r) {
      var key = r.proto + "/" + r.port;
      if (!merged[key]) {
        merged[key] = r;
      } else if (merged[key].host !== r.host) {
        // 0.0.0.0 和 :: 同时存在时保留更"通用"的那个
        if (r.host === "0.0.0.0" || r.host === "::") merged[key] = r;
      }
    });

    var list = Object.keys(merged).map(function (k) { return merged[k]; });
    list.sort(function (a, b) {
      if (a.port !== b.port) return a.port - b.port;
      return a.proto < b.proto ? -1 : 1;
    });

    if (!list.length) {
      tbody.innerHTML = '<tr><td colspan="6" class="empty">没有监听端口</td></tr>';
    } else {
      tbody.innerHTML = list.map(function (r) {
        return buildRow(r, dockerMap);
      }).join("");
    }

    summary.textContent = "共 " + list.length + " 个监听 · " +
      new Date().toLocaleTimeString("zh-CN", { hour12: false });

    Array.prototype.forEach.call(tbody.querySelectorAll("button.copy"), function (b) {
      b.addEventListener("click", function () {
        var a = b.getAttribute("data-addr");
        if (navigator.clipboard) {
          navigator.clipboard.writeText(a);
          var old = b.textContent;
          b.textContent = "已复制";
          setTimeout(function () { b.textContent = old; }, 1200);
        }
      });
    });
  }

  function showError(msg) {
    errBox.hidden = false;
    errBox.textContent = "读取端口失败：" + msg;
  }

  function load() {
    errBox.hidden = true;
    tbody.innerHTML = '<tr><td colspan="6" class="empty">读取中…</td></tr>';

    var opt = { superuser: "try", err: "message" };
    var tcpP = cockpit.spawn(["ss", "-Htlnp"], opt).catch(function () { return ""; });
    var udpP = cockpit.spawn(["ss", "-Hulnp"], opt).catch(function () { return ""; });
    var docP = cockpit.spawn(["docker", "ps", "--format", "{{.Names}}\t{{.Ports}}"], opt)
      .catch(function () { return ""; });

    Promise.all([tcpP, udpP, docP]).then(function (res) {
      render(res[0], res[1], res[2]);
    }).catch(function (e) {
      showError(e && e.message ? e.message : String(e));
    });
  }

  document.getElementById("refresh").addEventListener("click", load);
  load();
})();
