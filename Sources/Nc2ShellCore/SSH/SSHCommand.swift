import Foundation

public enum SSHCommand {
    package static let executable = "/usr/bin/ssh"

    package static func sessionArguments(profile: ConnectionProfile, controlPath: String,
                                         automatic: Bool, usingPassword: Bool,
                                         builder: (ConnectionProfile, String) throws -> [String]) throws -> [String] {
        // OpenSSH 采用首先出现的选项。预检和正式启动必须按相同顺序应用认证限制。
        var result = automatic ? automaticReconnectOptions(usingRememberedPassword: usingPassword) : []
        if usingPassword { result += rememberedPasswordOptions }
        result += ["-o", "RemoteCommand=none"]
        return result + (try builder(profile.validated(), controlPath))
    }

    enum Child { case sftp, command(String) }

    static func childArguments(profile: ConnectionProfile, controlPath: String, child: Child) throws -> [String] {
        let profile = try profile.validated()
        // 子通道只能复用现有 socket，主连接消失后即使启用了代理也不能另行登录。
        var args = ["-F", "/dev/null", "-T", "-p", String(profile.port), "-S", controlPath,
                    "-o", "ControlMaster=no", "-o", "BatchMode=yes", "-o", "ProxyCommand=/usr/bin/false",
                    "-o", "ForwardAgent=no", "-o", "ForwardX11=no"]
        if case .sftp = child { args.append("-s") }
        if !profile.username.isEmpty { args += ["-l", profile.username] }
        args += ["--", profile.host]
        switch child {
        case .sftp: args.append("sftp")
        case .command(let command): args.append(command)
        }
        return args
    }

    // askpass 没有认证类型字段；禁用任意服务端挑战，账号密码只交给标准 password 方法。
    public static let rememberedPasswordOptions = [
        "-o", "KbdInteractiveAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
        "-o", "PreferredAuthentications=publickey,password", "-o", "PasswordAuthentication=yes"
    ]
    public static func automaticReconnectOptions(usingRememberedPassword: Bool) -> [String] {
        ["-o", "StrictHostKeyChecking=yes", "-o", "KbdInteractiveAuthentication=no",
         "-o", "BatchMode=\(usingRememberedPassword ? "no" : "yes")"]
    }
    public static func arguments(profile: ConnectionProfile, controlPath: String) throws -> [String] {
        let profile = try profile.validated()
        var args = [
            "-tt", "-p", String(profile.port),
            "-o", "StrictHostKeyChecking=ask",
            "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-o", "ControlMaster=yes",
            "-o", "ControlPersist=no",
            "-o", "ForkAfterAuthentication=no",
            "-S", controlPath
        ]
        if !profile.username.isEmpty { args += ["-l", profile.username] }
        if !profile.identityFile.isEmpty {
            args += ["-i", (profile.identityFile as NSString).expandingTildeInPath]
        }
        // argv 边界和选项终止符防止主机输入被解释成额外命令。
        return args + ["--", profile.host]
    }
}
