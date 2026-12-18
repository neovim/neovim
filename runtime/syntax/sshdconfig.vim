" Vim syntax file
" Language:	OpenSSH server configuration file (sshd_config)
" Author:	David Necas (Yeti)
" Maintainer:	Jakub Jelen <jakuje at gmail dot com>
" Previous Maintainer:	Dominik Fischer <d dot f dot fischer at web dot de>
" Contributor:	Thilo Six
" Contributor:  Leonard Ehrenfried <leonard.ehrenfried@web.de>
" Contributor:  Karsten Hopp <karsten@redhat.com>
" Contributor:  Fionn Fitzmaurice (github.com/fionn)
" Originally:	2009-07-09
" Last Change:	2026 Dec 8
" 2026 Sep 27 by Vim project: update secure keywords #21376
" 2026 Sep 27 by Vim project: fix typo #21390
" 2026 Sep 28 by Vim project: update syntax file #21387
" SSH Version:	10.6p2
"

" Setup
" quit when a syntax file was already loaded
if exists("b:current_syntax")
  finish
endif

syn iskeyword _,-,a-z,A-Z,48-57


" case on
syn case match


" Comments
syn match sshdconfigComment "\%(^\|\s\)\zs#.*$" contains=sshdconfigTodo

syn keyword sshdconfigTodo TODO FIXME NOTE contained

" Constants
syn keyword sshdconfigYesNo yes no none all

syn keyword sshdconfigAddressFamily any inet inet6

syn keyword sshdconfigPrivilegeSeparation sandbox

syn keyword sshdconfigTcpForwarding local remote

syn keyword sshdconfigRootLogin prohibit-password without-password forced-commands-only

syn keyword sshdconfigPubkeyAuthOptions touch-required verify-required
syn match   sshdconfigPubkeyAuthOptions "\<max-pk-ok:\d\{1,3}\>"

syn keyword sshdconfigCiphers 3des-cbc aes128-cbc aes192-cbc aes256-cbc
syn keyword sshdconfigCiphers aes128-ctr aes192-ctr aes256-ctr
syn match   sshdconfigCiphers "\<\%(aes\%(128\|256\)-gcm\|chacha20-poly1305\)@openssh\.com\>"
syn keyword sshdconfigCiphersDeprecated blowfish-cbc cast128-cbc arcfour arcfour128 arcfour256
syn match   sshdconfigCiphersDeprecated "\<rijndael-cbc@lysator\.liu\.se\>"

syn keyword sshdconfigMAC hmac-sha1 hmac-sha1-96 hmac-sha2-256 hmac-sha2-512
syn match   sshdconfigMAC "\<hmac-sha1\%(-96\)\?-etm@openssh\.com\>"
syn match   sshdconfigMAC "\<hmac-sha2-\%(256\|512\)-etm@openssh\.com\>"
syn keyword sshdconfigMAC hmac-md5 hmac-md5-96
syn match   sshdconfigMAC "\<hmac-md5\%(-96\)\?-etm@openssh\.com\>"
syn match   sshdconfigMAC "\<umac-\%(64\|128\)\%(-etm\)\?@openssh\.com\>"
syn match   sshdconfigMACDeprecated "\<hmac-ripemd160\%(-etm\)\?@openssh\.com\>"

syn keyword sshdconfigHostKeyAlgo ssh-mldsa44-ed25519 ssh-mldsa44-ed25519-cert
syn keyword sshdconfigHostKeyAlgo ssh-ed25519 ssh-rsa
syn match   sshdconfigHostKeyAlgo "\<ssh-\%(ed25519\|rsa\)-cert-v01@openssh\.com\>"
syn match   sshdconfigHostKeyAlgo "\<sk-ssh-ed25519\%(-cert-v01\)\?@openssh\.com\>"
syn keyword sshdconfigHostKeyAlgo ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521
syn match   sshdconfigHostKeyAlgo "\<ecdsa-sha2-nistp\%(256\|384\|521\)-cert-v01@openssh\.com\>"
syn match   sshdconfigHostKeyAlgo "\<\%(webauthn-\)\?sk-ecdsa-sha2-nistp256\%(-cert-v01\)\?@openssh\.com\>"
syn keyword sshdconfigHostKeyAlgo rsa-sha2-256 rsa-sha2-512
syn match   sshdconfigHostKeyAlgo "\<rsa-sha2-\%(256\|512\)-cert-v01@openssh\.com\>"
syn keyword sshdconfigHostKeyAlgoDeprecated ssh-dss
syn match   sshdconfigHostKeyAlgoDeprecated "\<ssh-dss-cert-v01@openssh\.com\>"

syn keyword sshdconfigLogLevel QUIET FATAL ERROR INFO VERBOSE
syn keyword sshdconfigLogLevel DEBUG DEBUG1 DEBUG2 DEBUG3
syn keyword sshdconfigSysLogFacility DAEMON USER AUTH AUTHPRIV LOCAL0 LOCAL1
syn keyword sshdconfigSysLogFacility LOCAL2 LOCAL3 LOCAL4 LOCAL5 LOCAL6 LOCAL7

syn keyword sshdconfigCompression    delayed

syn match   sshdconfigIPQoS	"\<af[1-4][1-3]\>"
syn match   sshdconfigIPQoS	"\<cs[0-7]\>"
syn keyword sshdconfigIPQoS	ef le
syn keyword sshdconfigIPQoSDeprecated	lowdelay throughput reliability

syn keyword sshdconfigKexAlgo diffie-hellman-group1-sha1
syn keyword sshdconfigKexAlgo diffie-hellman-group14-sha1 diffie-hellman-group14-sha256
syn keyword sshdconfigKexAlgo diffie-hellman-group16-sha512
syn keyword sshdconfigKexAlgo diffie-hellman-group18-sha512
syn keyword sshdconfigKexAlgo diffie-hellman-group-exchange-sha1 diffie-hellman-group-exchange-sha256
syn keyword sshdconfigKexAlgo ecdh-sha2-nistp256 ecdh-sha2-nistp384 ecdh-sha2-nistp521
syn keyword sshdconfigKexAlgo mlkem768x25519-sha256 mlkem768nistp256-sha256 mlkem1024nistp384-sha384
syn keyword sshdconfigKexAlgo curve25519-sha256 sntrup761x25519-sha512
syn match   sshdconfigKexAlgo "\<curve25519-sha256@libssh\.org\>"
syn match   sshdconfigKexAlgo "\<sntrup761x25519-sha512@openssh\.com\>"
syn match   sshdconfigKexAlgoDeprecated "\<sntrup4591761x25519-sha512@tinyssh\.org\>"

syn keyword sshdconfigTunnel	point-to-point ethernet

syn keyword sshdconfigSubsystem internal-sftp

syn match sshdconfigVar	    "%[CDFfhiKksTtUu]\>"
syn match sshdconfigVar	    "%%"

syn match sshdconfigSpecial "[*?]"

syn match sshdconfigNumber "\<\d\+\>"
syn match sshdconfigHostPort "\<\%(\d\{1,3}\.\)\{3}\d\{1,3}\%(:\d\+\)\?\>"
syn match sshdconfigHostPort "\<\%([-a-zA-Z0-9]\+\.\)\+[-a-zA-Z0-9]\{2,}\%(:\d\+\)\?\>"
" FIXME: this matches quite a few things which are NOT valid IPv6 addresses
syn match sshdconfigHostPort "\<\%(\x\{,4}:\)\+\x\{,4}:\d\+\>"
syn match sshdconfigTime "\<\%(\d\+[sSmMhHdDwW]\)\+\>"


" case off
syn case ignore


" Keywords
" Also includes RDomain, but that is a keyword.
syn keyword sshdconfigMatch Host User Group Address LocalAddress LocalPort

syn keyword sshdconfigKeyword AcceptEnv
syn keyword sshdconfigKeyword AddressFamily
syn keyword sshdconfigKeyword AllowAgentForwarding
syn keyword sshdconfigKeyword AllowGroups
syn keyword sshdconfigKeyword AllowStreamLocalForwarding
syn keyword sshdconfigKeyword AllowTcpForwarding
syn keyword sshdconfigKeyword AllowUsers
syn keyword sshdconfigKeyword AuthenticationMethods
syn keyword sshdconfigKeyword AuthorizedKeysCommand
syn keyword sshdconfigKeyword AuthorizedKeysCommandUser
syn keyword sshdconfigKeyword AuthorizedKeysFile
syn keyword sshdconfigKeyword AuthorizedPrincipalsCommand
syn keyword sshdconfigKeyword AuthorizedPrincipalsCommandUser
syn keyword sshdconfigKeyword AuthorizedPrincipalsFile
syn keyword sshdconfigKeyword Banner
syn keyword sshdconfigKeyword CASignatureAlgorithms
syn keyword sshdconfigDeprecated ChallengeResponseAuthentication
syn keyword sshdconfigKeyword ChannelTimeout
syn keyword sshdconfigKeyword ChrootDirectory
syn keyword sshdconfigKeyword Ciphers
syn keyword sshdconfigKeyword ClientAliveCountMax
syn keyword sshdconfigKeyword ClientAliveInterval
syn keyword sshdconfigKeyword Compression
syn keyword sshdconfigKeyword DebianBanner
syn keyword sshdconfigKeyword DenyGroups
syn keyword sshdconfigKeyword DenyUsers
syn keyword sshdconfigKeyword DisableForwarding
syn keyword sshdconfigKeyword ExposeAuthInfo
syn keyword sshdconfigKeyword FingerprintHash
syn keyword sshdconfigKeyword ForceCommand
syn keyword sshdconfigKeyword GatewayPorts
syn keyword sshdconfigKeyword GSSAPIAuthentication
syn keyword sshdconfigKeyword GSSAPICleanupCredentials
syn keyword sshdconfigKeyword GSSAPIEnablek5users
syn keyword sshdconfigKeyword GSSAPIKexAlgorithms
syn keyword sshdconfigKeyword GSSAPIKeyExchange
syn keyword sshdconfigKeyword GSSAPIStoreCredentialsOnRekey
syn keyword sshdconfigKeyword GSSAPIDelegateCredentials
syn keyword sshdconfigKeyword GSSAPIStrictAcceptorCheck
syn keyword sshdconfigKeyword HostbasedAcceptedAlgorithms
syn keyword sshdconfigKeyword HostbasedAuthentication
syn keyword sshdconfigKeyword HostbasedUsesNameFromPacketOnly
syn keyword sshdconfigKeyword HostCertificate
syn keyword sshdconfigKeyword HostKey
syn keyword sshdconfigKeyword HostKeyAgent
syn keyword sshdconfigKeyword HostKeyAlgorithms
syn keyword sshdconfigKeyword IgnoreRhosts
syn keyword sshdconfigKeyword IgnoreUserKnownHosts
syn keyword sshdconfigKeyword Include
syn keyword sshdconfigKeyword IPQoS
syn keyword sshdconfigKeyword KbdInteractiveAuthentication
syn keyword sshdconfigKeyword KerberosAuthentication
syn keyword sshdconfigKeyword KerberosGetAFSToken
syn keyword sshdconfigKeyword KerberosOrLocalPasswd
syn keyword sshdconfigKeyword KerberosTicketCleanup
syn keyword sshdconfigKeyword KexAlgorithms
syn keyword sshdconfigKeyword ListenAddress
syn keyword sshdconfigKeyword LoginGraceTime
syn keyword sshdconfigKeyword LogLevel
syn keyword sshdconfigKeyword LogVerbose
syn keyword sshdconfigKeyword MACs
syn keyword sshdconfigKeyword Match
syn keyword sshdconfigKeyword MaxAuthTries
syn keyword sshdconfigKeyword MaxSessions
syn keyword sshdconfigKeyword MaxStartups
syn keyword sshdconfigKeyword ModuliFile
syn keyword sshdconfigKeyword PAMServiceName
syn keyword sshdconfigKeyword PasswordAuthentication
syn keyword sshdconfigKeyword PermitEmptyPasswords
syn keyword sshdconfigKeyword PermitListen
syn keyword sshdconfigKeyword PermitOpen
syn keyword sshdconfigKeyword PermitRootLogin
syn keyword sshdconfigKeyword PermitTTY
syn keyword sshdconfigKeyword PermitTunnel
syn keyword sshdconfigKeyword PermitUserEnvironment
syn keyword sshdconfigKeyword PermitUserRC
syn keyword sshdconfigKeyword PerSourceMaxStartups
syn keyword sshdconfigKeyword PerSourceNetBlockSize
syn keyword sshdconfigKeyword PerSourcePenalties
syn keyword sshdconfigKeyword PerSourcePenaltyExemptList
syn keyword sshdconfigKeyword PidFile
syn keyword sshdconfigKeyword Port
syn keyword sshdconfigKeyword PrintLastLog
syn keyword sshdconfigKeyword PrintMotd
syn keyword sshdconfigKeyword PubkeyAcceptedAlgorithms
syn keyword sshdconfigKeyword PubkeyAcceptedKeyTypes
syn keyword sshdconfigKeyword PubkeyAuthentication
syn keyword sshdconfigKeyword PubkeyAuthOptions
syn keyword sshdconfigKeyword RDomain
syn keyword sshdconfigKeyword RefuseConnection
syn keyword sshdconfigKeyword RekeyLimit
syn keyword sshdconfigKeyword RequiredRSASize
syn keyword sshdconfigKeyword RevokedKeys
syn keyword sshdconfigKeyword SecurityKeyProvider
syn keyword sshdconfigKeyword SetEnv
syn keyword sshdconfigKeyword SshdAuthPath
syn keyword sshdconfigKeyword SshdSessionPath
syn keyword sshdconfigKeyword StreamLocalBindMask
syn keyword sshdconfigKeyword StreamLocalBindUnlink
syn keyword sshdconfigKeyword StrictModes
syn keyword sshdconfigKeyword Subsystem
syn keyword sshdconfigKeyword SyslogFacility
syn keyword sshdconfigKeyword TCPKeepAlive
syn keyword sshdconfigKeyword TrustedUserCAKeys
syn keyword sshdconfigKeyword UnusedConnectionTimeout
syn keyword sshdconfigKeyword UseDNS
syn keyword sshdconfigKeyword UsePAM
syn keyword sshdconfigKeyword VersionAddendum
syn keyword sshdconfigKeyword WarnWeakCrypto
syn keyword sshdconfigKeyword X11DisplayOffset
syn keyword sshdconfigKeyword X11Forwarding
syn keyword sshdconfigKeyword X11MaxDisplays
syn keyword sshdconfigKeyword X11UseLocalhost
syn keyword sshdconfigKeyword XAuthLocation


" Define the default highlighting

hi def link sshdconfigComment              Comment
hi def link sshdconfigTodo                 Todo
hi def link sshdconfigHostPort             sshdconfigConstant
hi def link sshdconfigTime                 Number
hi def link sshdconfigNumber               Number
hi def link sshdconfigConstant             Constant
hi def link sshdconfigYesNo                Boolean
hi def link sshdconfigAddressFamily        sshdconfigEnum
hi def link sshdconfigPrivilegeSeparation  sshdconfigEnum
hi def link sshdconfigTcpForwarding        sshdconfigEnum
hi def link sshdconfigCiphers              sshdconfigEnum
hi def link sshdconfigCiphersDeprecated    sshdconfigDeprecated
hi def link sshdconfigMAC                  sshdconfigEnum
hi def link sshdconfigMACDeprecated        sshdconfigDeprecated
hi def link sshdconfigHostKeyAlgo          sshdconfigEnum
hi def link sshdconfigHostKeyAlgoDeprecated sshdconfigDeprecated
hi def link sshdconfigRootLogin            sshdconfigEnum
hi def link sshdconfigLogLevel             sshdconfigEnum
hi def link sshdconfigSysLogFacility       sshdconfigEnum
hi def link sshdconfigVar                  sshdconfigEnum
hi def link sshdconfigCompression          sshdconfigEnum
hi def link sshdconfigIPQoS                sshdconfigEnum
hi def link sshdconfigIPQoSDeprecated      sshdconfigDeprecated
hi def link sshdconfigKexAlgo              sshdconfigEnum
hi def link sshdconfigKexAlgoDeprecated    sshdconfigDeprecated
hi def link sshdconfigTunnel               sshdconfigEnum
hi def link sshdconfigSubsystem            sshdconfigEnum
hi def link sshdconfigPubkeyAuthOptions    sshdconfigEnum
hi def link sshdconfigEnum                 Function
hi def link sshdconfigSpecial              Special
hi def link sshdconfigKeyword              Keyword
hi def link sshdconfigMatch                Type
hi def link sshdconfigDeprecated           Error

let b:current_syntax = "sshdconfig"

" vim:set ts=8 sw=2 sts=2:
