import Foundation

public enum SampleDataFactory {
    public static func defaultSnapshot() -> VaultSnapshot {
        let now = Date()
        let oneHourAgo = now.addingTimeInterval(-3_600)
        let sixHoursAgo = now.addingTimeInterval(-21_600)
        let oneDayAgo = now.addingTimeInterval(-86_400)
        let threeDaysAgo = now.addingTimeInterval(-259_200)

        let cloudGroupId = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
        let homeLabGroupId = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
        let devGroupId = UUID(uuidString: "10000000-0000-0000-0000-000000000003")!

        let groups: [HostGroup] = [
            HostGroup(
                id: cloudGroupId,
                name: "Cloud VPS",
                icon: "cloud.fill",
                defaultUsername: "ubuntu",
                defaultPort: 22,
                sortOrder: 0
            ),
            HostGroup(
                id: homeLabGroupId,
                name: "Lab Servers",
                icon: "server.rack",
                defaultUsername: "demo",
                defaultPort: 22,
                sortOrder: 1
            ),
            HostGroup(
                id: devGroupId,
                name: "Bastion & Dev",
                icon: "terminal.fill",
                defaultUsername: "ops",
                defaultPort: 22,
                sortOrder: 2
            )
        ]

        let cloudHostId = UUID(uuidString: "20000000-0000-0000-0000-000000000001")!
        let labHostId = UUID(uuidString: "20000000-0000-0000-0000-000000000002")!
        let bastionHostId = UUID(uuidString: "20000000-0000-0000-0000-000000000003")!
        let localDevHostId = UUID(uuidString: "20000000-0000-0000-0000-000000000004")!

        let hosts: [Host] = [
            Host(
                id: cloudHostId,
                label: "Demo Cloud VPS",
                hostname: "203.0.113.42",
                port: 22,
                username: "ubuntu",
                authMethod: .sshAgent,
                groupId: cloudGroupId,
                tags: ["cloud", "arm64", "docker"],
                startupSnippet: "docker ps --format 'table {{.Names}}\\t{{.Status}}'",
                themeId: "termflow-midnight",
                keepAliveSeconds: 30,
                compression: false,
                isFavorite: true,
                lastConnectedAt: oneHourAgo,
                notes: "Sample cloud Linux instance running Docker containers.",
                createdAt: threeDaysAgo,
                updatedAt: oneHourAgo
            ),
            Host(
                id: labHostId,
                label: "Lab Server",
                hostname: "192.0.2.10",
                port: 22,
                username: "demo",
                authMethod: .sshAgent,
                groupId: homeLabGroupId,
                tags: ["lab", "docker"],
                themeId: "tokyo-night",
                keepAliveSeconds: 30,
                compression: false,
                isFavorite: true,
                lastConnectedAt: sixHoursAgo,
                notes: "Sample staging server for Docker Compose stacks and testing.",
                createdAt: threeDaysAgo,
                updatedAt: sixHoursAgo
            ),
            Host(
                id: bastionHostId,
                label: "Jump Bastion",
                hostname: "bastion.example.com",
                port: 2222,
                username: "ops",
                authMethod: .sshAgent,
                groupId: devGroupId,
                tags: ["bastion", "jump"],
                themeId: "nord",
                keepAliveSeconds: 20,
                compression: true,
                isFavorite: false,
                lastConnectedAt: oneDayAgo,
                notes: "Sample SSH jump host for internal lab and staging access.",
                createdAt: threeDaysAgo,
                updatedAt: oneDayAgo
            ),
            Host(
                id: localDevHostId,
                label: "Local Dev",
                hostname: "127.0.0.1",
                port: 22,
                username: "dev",
                authMethod: .sshAgent,
                groupId: devGroupId,
                jumpHostId: nil,
                tags: ["local", "dev"],
                themeId: "catppuccin-mocha",
                keepAliveSeconds: 30,
                compression: false,
                isFavorite: false,
                lastConnectedAt: threeDaysAgo,
                notes: "Sample loopback SSH target for testing and tooling.",
                createdAt: threeDaysAgo,
                updatedAt: threeDaysAgo
            )
        ]

        let portForwards: [PortForwardRule] = [
            PortForwardRule(
                id: UUID(uuidString: "30000000-0000-0000-0000-000000000001")!,
                label: "Cloud Postgres Tunnel",
                hostId: cloudHostId,
                direction: .local,
                bindAddress: "127.0.0.1",
                localPort: 15432,
                remoteHost: "127.0.0.1",
                remotePort: 5432,
                autoStart: false
            ),
            PortForwardRule(
                id: UUID(uuidString: "30000000-0000-0000-0000-000000000002")!,
                label: "Bastion SOCKS5 Proxy",
                hostId: bastionHostId,
                direction: .dynamic,
                bindAddress: "127.0.0.1",
                localPort: 1080,
                remoteHost: "127.0.0.1",
                remotePort: 0,
                autoStart: false
            )
        ]

        let snippets: [Snippet] = [
            // Headline screenshot parity snippets (5 core workflow commands)
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000001")!,
                label: "Edit SSH Public Key",
                command: "vi ~/.ssh/id_rsa.pub",
                category: "SSH",
                tags: ["ssh", "key"],
                autoExecute: true,
                usageCount: 28,
                lastUsedAt: oneHourAgo,
                createdAt: threeDaysAgo,
                updatedAt: oneHourAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000002")!,
                label: "Pull Python 3.12 Image",
                command: "docker pull python:3.12-slim",
                category: "Docker",
                tags: ["docker", "python"],
                autoExecute: true,
                usageCount: 26,
                lastUsedAt: oneHourAgo,
                createdAt: threeDaysAgo,
                updatedAt: oneHourAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000003")!,
                label: "Pull Origin Main",
                command: "git pull origin main",
                category: "Git",
                tags: ["git", "pull"],
                autoExecute: true,
                usageCount: 24,
                lastUsedAt: sixHoursAgo,
                createdAt: threeDaysAgo,
                updatedAt: sixHoursAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000004")!,
                label: "Pull Upstream Develop",
                command: "git pull upstream develop",
                category: "Git",
                tags: ["git", "pull", "upstream"],
                autoExecute: true,
                usageCount: 22,
                lastUsedAt: sixHoursAgo,
                createdAt: threeDaysAgo,
                updatedAt: sixHoursAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000005")!,
                label: "Push Example App Image",
                command: "docker push ghcr.io/example/app:latest",
                category: "Docker",
                tags: ["docker", "push", "registry"],
                autoExecute: true,
                usageCount: 21,
                lastUsedAt: oneDayAgo,
                createdAt: threeDaysAgo,
                updatedAt: oneDayAgo
            ),

            // Docker & Compose
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000006")!,
                label: "Docker Running Containers",
                command: "docker ps --format 'table {{.Names}}\\t{{.Image}}\\t{{.Status}}\\t{{.Ports}}'",
                category: "Docker",
                tags: ["docker", "status"],
                usageCount: 19,
                lastUsedAt: oneHourAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000007")!,
                label: "Docker Compose Up Detached",
                command: "docker compose up -d --remove-orphans",
                category: "Docker",
                tags: ["docker", "compose"],
                usageCount: 18,
                lastUsedAt: sixHoursAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000008")!,
                label: "Docker Compose Tail Logs",
                command: "docker compose logs -f --tail={{lines:100}} {{service}}",
                category: "Docker",
                tags: ["docker", "logs", "template"],
                usageCount: 15,
                lastUsedAt: oneDayAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000009")!,
                label: "Docker Exec Shell",
                command: "docker exec -it {{container}} /bin/sh",
                category: "Docker",
                tags: ["docker", "exec", "template"],
                usageCount: 14,
                lastUsedAt: oneDayAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000010")!,
                label: "Docker Prune Unused",
                command: "docker system prune -af --volumes",
                category: "Docker",
                tags: ["docker", "cleanup"],
                autoExecute: false,
                usageCount: 7
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000011")!,
                label: "Docker Live Stats",
                command: "docker stats --no-stream --format 'table {{.Name}}\\t{{.CPUPerc}}\\t{{.MemUsage}}'",
                category: "Docker",
                tags: ["docker", "monitor"],
                usageCount: 11
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000012")!,
                label: "Docker Buildx ARM64",
                command: "docker buildx build --platform linux/arm64 -t {{image}}:{{tag:latest}} .",
                category: "Docker",
                tags: ["docker", "arm64", "build", "template"],
                usageCount: 9
            ),

            // Git
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000013")!,
                label: "Git Status Short",
                command: "git status -sb",
                category: "Git",
                tags: ["git"],
                usageCount: 17,
                lastUsedAt: oneHourAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000014")!,
                label: "Git Pretty Log",
                command: "git log --oneline --graph --decorate -n {{count:20}}",
                category: "Git",
                tags: ["git", "log", "template"],
                usageCount: 13
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000015")!,
                label: "Git Fetch & Rebase",
                command: "git fetch --all --prune && git rebase origin/{{branch:main}}",
                category: "Git",
                tags: ["git", "rebase", "template"],
                usageCount: 10
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000016")!,
                label: "Git Diff Stat",
                command: "git diff --stat",
                category: "Git",
                tags: ["git", "diff"],
                usageCount: 8
            ),

            // Systemd
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000017")!,
                label: "Systemd Service Status",
                command: "sudo systemctl status {{service}} --no-pager -l",
                category: "Systemd",
                tags: ["systemd", "service", "template"],
                usageCount: 16,
                lastUsedAt: sixHoursAgo
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000018")!,
                label: "Systemd Restart Service",
                command: "sudo systemctl daemon-reload && sudo systemctl restart {{service}}",
                category: "Systemd",
                tags: ["systemd", "restart", "template"],
                usageCount: 14
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000019")!,
                label: "Journalctl Follow Unit",
                command: "sudo journalctl -u {{service}} -f -n {{lines:100}}",
                category: "Systemd",
                tags: ["systemd", "logs", "template"],
                usageCount: 15
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000020")!,
                label: "Systemd Failed Units",
                command: "systemctl --failed --no-pager",
                category: "Systemd",
                tags: ["systemd", "health"],
                usageCount: 6
            ),

            // Nginx
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000021")!,
                label: "Nginx Test & Reload",
                command: "sudo nginx -t && sudo systemctl reload nginx",
                category: "Nginx",
                tags: ["nginx", "reload"],
                usageCount: 12
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000022")!,
                label: "Nginx Error Log Tail",
                command: "sudo tail -f /var/log/nginx/error.log",
                category: "Nginx",
                tags: ["nginx", "logs"],
                usageCount: 9
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000023")!,
                label: "Certbot Renew Dry Run",
                command: "sudo certbot renew --dry-run",
                category: "Nginx",
                tags: ["ssl", "certbot"],
                usageCount: 5
            ),

            // Network
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000024")!,
                label: "Listening TCP/UDP Ports",
                command: "sudo ss -tulpn",
                category: "Network",
                tags: ["network", "ports"],
                usageCount: 16
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000025")!,
                label: "Check Port Owner (lsof)",
                command: "sudo lsof -iTCP:{{port:8080}} -sTCP:LISTEN -n -P",
                category: "Network",
                tags: ["network", "port", "template"],
                usageCount: 11
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000026")!,
                label: "Curl Timing Breakdown",
                command: "curl -sS -o /dev/null -w 'dns:%{time_namelookup}s connect:%{time_connect}s tls:%{time_appconnect}s total:%{time_total}s code:%{http_code}\\n' {{url}}",
                category: "Network",
                tags: ["network", "curl", "http", "template"],
                usageCount: 8
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000027")!,
                label: "Check Public IP",
                command: "curl -s https://ifconfig.me && echo",
                category: "Network",
                tags: ["network", "ip"],
                usageCount: 7
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000028")!,
                label: "UFW Firewall Status",
                command: "sudo ufw status numbered",
                category: "Network",
                tags: ["firewall", "security"],
                usageCount: 6
            ),

            // Linux / System
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000029")!,
                label: "Disk Usage Summary",
                command: "df -hT --exclude-type=tmpfs --exclude-type=devtmpfs",
                category: "Linux",
                tags: ["disk", "system"],
                usageCount: 14
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000030")!,
                label: "Top Directory Sizes",
                command: "du -sh {{path:.}}/* | sort -hr | head -n 20",
                category: "Linux",
                tags: ["disk", "du", "template"],
                usageCount: 12
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000031")!,
                label: "Memory & Swap Overview",
                command: "free -h && uptime",
                category: "Linux",
                tags: ["memory", "system"],
                usageCount: 10
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000032")!,
                label: "Top CPU Processes",
                command: "ps aux --sort=-%cpu | head -n 15",
                category: "Linux",
                tags: ["process", "cpu"],
                usageCount: 9
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000033")!,
                label: "Rsync Archive With Progress",
                command: "rsync -avzP --delete {{source}} {{destination}}",
                category: "Linux",
                tags: ["rsync", "backup", "template"],
                autoExecute: false,
                usageCount: 8
            ),
            Snippet(
                id: UUID(uuidString: "40000000-0000-0000-0000-000000000034")!,
                label: "Authorized Keys Inspection",
                command: "cat ~/.ssh/authorized_keys",
                category: "SSH",
                tags: ["ssh", "keys"],
                usageCount: 7
            )
        ]

        return VaultSnapshot(
            schemaVersion: 1,
            groups: groups,
            hosts: hosts,
            keys: [],
            snippets: snippets,
            portForwards: portForwards,
            settings: AppSettings()
        )
    }
}
