#include "CredProvider.h"

namespace
{
    std::mutex g_logMutex;

    std::string WideToUtf8(const std::wstring& wide)
    {
        if (wide.empty()) return "";
        int len = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
        if (len <= 0) return "";
        std::string out(static_cast<size_t>(len), '\0');
        WideCharToMultiByte(CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()), out.data(), len, nullptr, nullptr);
        return out;
    }

    std::wstring Utf8ToWide(const std::string& utf8)
    {
        if (utf8.empty()) return L"";
        int len = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()), nullptr, 0);
        if (len <= 0) return L"";
        std::wstring out(static_cast<size_t>(len), L'\0');
        MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()), out.data(), len);
        return out;
    }

    std::string JsonEscape(const std::string& input)
    {
        std::string out;
        out.reserve(input.size() + 8);
        for (char c : input)
        {
            switch (c)
            {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\r': out += "\\r"; break;
            case '\n': out += "\\n"; break;
            case '\t': out += "\\t"; break;
            default:
                if (static_cast<unsigned char>(c) >= 0x20) out.push_back(c);
                break;
            }
        }
        return out;
    }

    // Non-sensitive lifecycle diagnostic logger (NEVER logs passwords).
    void AppendDiagLog(const std::string& msg)
    {
        std::lock_guard<std::mutex> lock(g_logMutex);
        CreateDirectoryW(L"C:\\ProgramData\\OpenSesame", nullptr);
        const wchar_t* logPath = L"C:\\ProgramData\\OpenSesame\\credprovider.log";

        WIN32_FILE_ATTRIBUTE_DATA attrs{};
        if (GetFileAttributesExW(logPath, GetFileExInfoStandard, &attrs) &&
            attrs.nFileSizeHigh == 0 && attrs.nFileSizeLow > 256 * 1024)
        {
            DeleteFileW(logPath);
        }

        HANDLE hFile = CreateFileW(
            logPath,
            FILE_APPEND_DATA,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            nullptr,
            OPEN_ALWAYS,
            FILE_ATTRIBUTE_NORMAL,
            nullptr);
        if (hFile == INVALID_HANDLE_VALUE) return;

        SYSTEMTIME st{};
        GetLocalTime(&st);
        char prefix[64]{};
        std::snprintf(
            prefix,
            sizeof(prefix),
            "[%04u-%02u-%02u %02u:%02u:%02u.%03u] ",
            st.wYear, st.wMonth, st.wDay,
            st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);

        std::string line = std::string(prefix) + msg + "\r\n";
        DWORD written = 0;
        WriteFile(hFile, line.data(), static_cast<DWORD>(line.size()), &written, nullptr);
        CloseHandle(hFile);
    }

    std::wstring GetLocalComputerNameW()
    {
        wchar_t buf[MAX_COMPUTERNAME_LENGTH + 2]{};
        DWORD size = MAX_COMPUTERNAME_LENGTH + 1;
        if (GetComputerNameW(buf, &size) && size > 0)
        {
            return std::wstring(buf, size);
        }
        return L"";
    }

    int HexDigitValue(wchar_t ch)
    {
        if (ch >= L'0' && ch <= L'9') return ch - L'0';
        if (ch >= L'a' && ch <= L'f') return 10 + (ch - L'a');
        if (ch >= L'A' && ch <= L'F') return 10 + (ch - L'A');
        return -1;
    }

    // Zero-dependency UTF-16 JSON field extractor supporting standard escapes + \uXXXX (for special password chars)
    std::wstring ExtractJsonWideField(const std::wstring& json, const std::wstring& key)
    {
        std::wstring needle = L"\"" + key + L"\"";
        size_t pos = json.find(needle);
        if (pos == std::wstring::npos) return L"";
        pos = json.find(L':', pos + needle.size());
        if (pos == std::wstring::npos) return L"";
        pos = json.find(L'"', pos + 1);
        if (pos == std::wstring::npos) return L"";
        pos++; // skip opening quote

        std::wstring result;
        while (pos < json.size())
        {
            wchar_t c = json[pos++];
            if (c == L'\\' && pos < json.size())
            {
                wchar_t esc = json[pos++];
                switch (esc)
                {
                case L'"': result.push_back(L'"'); break;
                case L'\\': result.push_back(L'\\'); break;
                case L'/': result.push_back(L'/'); break;
                case L'b': result.push_back(L'\b'); break;
                case L'f': result.push_back(L'\f'); break;
                case L'n': result.push_back(L'\n'); break;
                case L'r': result.push_back(L'\r'); break;
                case L't': result.push_back(L'\t'); break;
                case L'u':
                    if (pos + 4 <= json.size())
                    {
                        int h0 = HexDigitValue(json[pos]);
                        int h1 = HexDigitValue(json[pos + 1]);
                        int h2 = HexDigitValue(json[pos + 2]);
                        int h3 = HexDigitValue(json[pos + 3]);
                        if (h0 >= 0 && h1 >= 0 && h2 >= 0 && h3 >= 0)
                        {
                            wchar_t codeUnit = static_cast<wchar_t>((h0 << 12) | (h1 << 8) | (h2 << 4) | h3);
                            result.push_back(codeUnit);
                            pos += 4;
                        }
                    }
                    break;
                default: result.push_back(esc); break;
                }
            }
            else if (c == L'"')
            {
                break;
            }
            else
            {
                result.push_back(c);
            }
        }
        return result;
    }

    HRESULT LookupNegotiatePackage(ULONG* pulPackage)
    {
        HANDLE hLsa = nullptr;
        NTSTATUS st = LsaConnectUntrusted(&hLsa);
        if (st < 0) return HRESULT_FROM_NT(st);

        const char pkgName[] = "Negotiate";
        LSA_STRING lsaName{};
        lsaName.Buffer = const_cast<PCHAR>(pkgName);
        lsaName.Length = static_cast<USHORT>(sizeof(pkgName) - 1);
        lsaName.MaximumLength = static_cast<USHORT>(sizeof(pkgName));

        st = LsaLookupAuthenticationPackage(hLsa, &lsaName, pulPackage);
        LsaDeregisterLogonProcess(hLsa);
        return (st < 0) ? HRESULT_FROM_NT(st) : S_OK;
    }

    // Packs a flat contiguous KERB_INTERACTIVE_UNLOCK_LOGON buffer with relative byte offsets
    // matching Microsoft's official SampleV2CredentialProvider KerbInteractiveUnlockLogonPack.
    HRESULT PackInteractiveUnlockLogon(
        CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus,
        const std::wstring& domain,
        const std::wstring& username,
        const std::wstring& password,
        BYTE** ppbBuffer,
        DWORD* pcbBuffer)
    {
        const size_t domBytes = (domain.size() + 1) * sizeof(wchar_t);
        const size_t userBytes = (username.size() + 1) * sizeof(wchar_t);
        const size_t passBytes = (password.size() + 1) * sizeof(wchar_t);
        const size_t headerSize = sizeof(KERB_INTERACTIVE_UNLOCK_LOGON);
        const size_t totalSize = headerSize + domBytes + userBytes + passBytes;

        BYTE* buf = static_cast<BYTE*>(CoTaskMemAlloc(totalSize));
        if (!buf) return E_OUTOFMEMORY;
        ZeroMemory(buf, totalSize);

        auto* logon = reinterpret_cast<KERB_INTERACTIVE_UNLOCK_LOGON*>(buf);
        logon->Logon.MessageType = (cpus == CPUS_UNLOCK_WORKSTATION)
            ? KerbWorkstationUnlockLogon
            : KerbInteractiveLogon;

        size_t offset = headerSize;

        // Domain (never empty for local accounts; resolved via QualifiedUserName or GetComputerNameW)
        memcpy(buf + offset, domain.c_str(), domBytes);
        logon->Logon.LogonDomainName.Length = static_cast<USHORT>(domain.size() * sizeof(wchar_t));
        logon->Logon.LogonDomainName.MaximumLength = static_cast<USHORT>(domBytes);
        logon->Logon.LogonDomainName.Buffer = reinterpret_cast<PWSTR>(static_cast<ULONG_PTR>(offset));
        offset += domBytes;

        // Username
        memcpy(buf + offset, username.c_str(), userBytes);
        logon->Logon.UserName.Length = static_cast<USHORT>(username.size() * sizeof(wchar_t));
        logon->Logon.UserName.MaximumLength = static_cast<USHORT>(userBytes);
        logon->Logon.UserName.Buffer = reinterpret_cast<PWSTR>(static_cast<ULONG_PTR>(offset));
        offset += userBytes;

        // Password
        memcpy(buf + offset, password.c_str(), passBytes);
        logon->Logon.Password.Length = static_cast<USHORT>(password.size() * sizeof(wchar_t));
        logon->Logon.Password.MaximumLength = static_cast<USHORT>(passBytes);
        logon->Logon.Password.Buffer = reinterpret_cast<PWSTR>(static_cast<ULONG_PTR>(offset));

        *ppbBuffer = buf;
        *pcbBuffer = static_cast<DWORD>(totalSize);
        return S_OK;
    }
}

// ============================================================================
// CredProviderSharedState
// ============================================================================

void CredProviderSharedState::SetActivePipe(HANDLE hPipe)
{
    std::lock_guard<std::mutex> lock(pipeWriteMutex);
    hActivePipe = hPipe;
}

void CredProviderSharedState::ClearActivePipe(HANDLE hPipe)
{
    std::lock_guard<std::mutex> lock(pipeWriteMutex);
    if (hActivePipe == hPipe)
    {
        hActivePipe = INVALID_HANDLE_VALUE;
    }
}

void CredProviderSharedState::SendStatusLine(const std::string& jsonLine)
{
    std::lock_guard<std::mutex> lock(pipeWriteMutex);
    if (hActivePipe == INVALID_HANDLE_VALUE) return;
    std::string payload = jsonLine + "\n";
    DWORD written = 0;
    WriteFile(hActivePipe, payload.data(), static_cast<DWORD>(payload.size()), &written, nullptr);
}

// ============================================================================
// SesameCredential (ICredentialProviderCredential2)
// ============================================================================

SesameCredential::SesameCredential()
{
    DllAddRef();
}

SesameCredential::~SesameCredential()
{
    ClearSensitiveMemory();
    if (_pCredEvents)
    {
        _pCredEvents->Release();
        _pCredEvents = nullptr;
    }
    DllRelease();
}

void SesameCredential::ClearSensitiveMemory()
{
    if (!_password.empty())
    {
        SecureZeroMemory(_password.data(), _password.size() * sizeof(wchar_t));
        _password.clear();
    }
}

HRESULT SesameCredential::Initialize(
    CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus,
    std::shared_ptr<CredProviderSharedState> shared,
    const std::wstring& userSid,
    const std::wstring& domain,
    const std::wstring& username,
    const std::wstring& password)
{
    _cpus = cpus;
    _shared = std::move(shared);
    _userSid = userSid;
    _domain = domain;
    _username = username;
    _password = password;
    return S_OK;
}

IFACEMETHODIMP_(ULONG) SesameCredential::AddRef()
{
    return InterlockedIncrement(&_cRef);
}

IFACEMETHODIMP_(ULONG) SesameCredential::Release()
{
    LONG c = InterlockedDecrement(&_cRef);
    if (c == 0) delete this;
    return c;
}

IFACEMETHODIMP SesameCredential::QueryInterface(REFIID riid, void** ppv)
{
    static const QITAB qit[] =
    {
        QITABENT(SesameCredential, ICredentialProviderCredential2),
        QITABENT(SesameCredential, ICredentialProviderCredential),
        { 0 }
    };
    return QISearch(this, qit, riid, ppv);
}

IFACEMETHODIMP SesameCredential::Advise(ICredentialProviderCredentialEvents* pcpce)
{
    if (_pCredEvents) _pCredEvents->Release();
    _pCredEvents = pcpce;
    if (_pCredEvents) _pCredEvents->AddRef();
    return S_OK;
}

IFACEMETHODIMP SesameCredential::UnAdvise()
{
    if (_pCredEvents)
    {
        _pCredEvents->Release();
        _pCredEvents = nullptr;
    }
    return S_OK;
}

IFACEMETHODIMP SesameCredential::SetSelected(BOOL* pbAutoLogon)
{
    bool autoLogon = !_password.empty() && _shared && _shared->autoLogonPending.load();
    if (pbAutoLogon) *pbAutoLogon = autoLogon ? TRUE : FALSE;
    AppendDiagLog(std::string("SetSelected pbAutoLogon=") + (autoLogon ? "TRUE" : "FALSE"));
    return S_OK;
}

IFACEMETHODIMP SesameCredential::SetDeselected() { return S_OK; }

IFACEMETHODIMP SesameCredential::GetFieldState(
    DWORD dwFieldID,
    CREDENTIAL_PROVIDER_FIELD_STATE* pcpfs,
    CREDENTIAL_PROVIDER_FIELD_INTERACTIVE_STATE* pcpfis)
{
    if (!pcpfs || !pcpfis) return E_INVALIDARG;
    *pcpfis = CPFIS_NONE;
    switch (dwFieldID)
    {
    case SFI_TILEIMAGE:
    case SFI_LABEL:
    case SFI_STATUS:
        *pcpfs = CPFS_DISPLAY_IN_BOTH;
        return S_OK;
    default:
        return E_INVALIDARG;
    }
}

IFACEMETHODIMP SesameCredential::GetStringValue(DWORD dwFieldID, PWSTR* ppwsz)
{
    if (!ppwsz) return E_INVALIDARG;
    switch (dwFieldID)
    {
    case SFI_LABEL:
        return SHStrDupW(L"芝麻开门", ppwsz);
    case SFI_STATUS:
        return SHStrDupW(_password.empty() ? L"靠近即可自动解锁" : L"身份验证通过，正在开门...", ppwsz);
    default:
        return E_NOTIMPL;
    }
}

IFACEMETHODIMP SesameCredential::GetBitmapValue(DWORD, HBITMAP* phbmp)
{
    if (phbmp) *phbmp = nullptr;
    return E_NOTIMPL;
}

IFACEMETHODIMP SesameCredential::GetCheckboxValue(DWORD, BOOL*, PWSTR*) { return E_NOTIMPL; }
IFACEMETHODIMP SesameCredential::GetComboBoxValueCount(DWORD, DWORD*, DWORD*) { return E_NOTIMPL; }
IFACEMETHODIMP SesameCredential::GetComboBoxValueAt(DWORD, DWORD, PWSTR*) { return E_NOTIMPL; }
IFACEMETHODIMP SesameCredential::GetSubmitButtonValue(DWORD, DWORD*) { return E_NOTIMPL; }
IFACEMETHODIMP SesameCredential::SetStringValue(DWORD, PCWSTR) { return E_NOTIMPL; }
IFACEMETHODIMP SesameCredential::SetCheckboxValue(DWORD, BOOL) { return E_NOTIMPL; }
IFACEMETHODIMP SesameCredential::SetComboBoxSelectedValue(DWORD, DWORD) { return E_NOTIMPL; }
IFACEMETHODIMP SesameCredential::CommandLinkClicked(DWORD) { return E_NOTIMPL; }

IFACEMETHODIMP SesameCredential::GetSerialization(
    CREDENTIAL_PROVIDER_GET_SERIALIZATION_RESPONSE* pcpgsr,
    CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION* pcpcs,
    PWSTR* ppwszOptionalStatusText,
    CREDENTIAL_PROVIDER_STATUS_ICON* pcpsiOptionalStatusIcon)
{
    if (!pcpgsr || !pcpcs) return E_INVALIDARG;
    *pcpgsr = CPGSR_NO_CREDENTIAL_NOT_FINISHED;
    if (ppwszOptionalStatusText) *ppwszOptionalStatusText = nullptr;
    if (pcpsiOptionalStatusIcon) *pcpsiOptionalStatusIcon = CPSI_NONE;

    if (_username.empty() || _password.empty())
    {
        AppendDiagLog("GetSerialization skipped: empty username or already consumed password");
        return S_OK;
    }

    // Disarm auto-logon flag NOW (inside GetSerialization, NEVER in GetCredentialCount) to prevent retry loops.
    if (_shared)
    {
        _shared->autoLogonPending.store(false);
    }

    ULONG authPkg = 0;
    HRESULT hr = LookupNegotiatePackage(&authPkg);
    if (FAILED(hr))
    {
        ClearSensitiveMemory();
        char buf[128]{};
        std::snprintf(buf, sizeof(buf), "LookupNegotiatePackage failed hr=0x%08lX", static_cast<unsigned long>(hr));
        AppendDiagLog(buf);
        return hr;
    }

    BYTE* serialized = nullptr;
    DWORD cbSerialized = 0;
    hr = PackInteractiveUnlockLogon(_cpus, _domain, _username, _password, &serialized, &cbSerialized);

    // Wipe password from credential memory immediately after serialization
    ClearSensitiveMemory();

    if (FAILED(hr))
    {
        char buf[128]{};
        std::snprintf(buf, sizeof(buf), "PackInteractiveUnlockLogon failed hr=0x%08lX", static_cast<unsigned long>(hr));
        AppendDiagLog(buf);
        return hr;
    }

    pcpcs->ulAuthenticationPackage = authPkg;
    pcpcs->clsidCredentialProvider = CLSID_SesameCredProvider;
    pcpcs->rgbSerialization = serialized;
    pcpcs->cbSerialization = cbSerialized;
    *pcpgsr = CPGSR_RETURN_CREDENTIAL_FINISHED;

    std::string domUtf8 = JsonEscape(WideToUtf8(_domain));
    std::string userUtf8 = JsonEscape(WideToUtf8(_username));
    char msg[512]{};
    std::snprintf(
        msg,
        sizeof(msg),
        "{\"evt\":\"SERIALIZED\",\"cpus\":%d,\"domain\":\"%s\",\"user\":\"%s\",\"hasSid\":%s}",
        static_cast<int>(_cpus),
        domUtf8.c_str(),
        userUtf8.c_str(),
        _userSid.empty() ? "false" : "true");
    AppendDiagLog(std::string("GetSerialization OK: ") + msg);
    if (_shared) _shared->SendStatusLine(msg);
    return S_OK;
}

IFACEMETHODIMP SesameCredential::ReportResult(
    NTSTATUS ntsStatus,
    NTSTATUS ntsSubstatus,
    PWSTR* ppwszOptionalStatusText,
    CREDENTIAL_PROVIDER_STATUS_ICON* pcpsiOptionalStatusIcon)
{
    char msg[256]{};
    std::snprintf(
        msg,
        sizeof(msg),
        "{\"evt\":\"RESULT\",\"ntStatus\":\"0x%08lX\",\"subStatus\":\"0x%08lX\"}",
        static_cast<unsigned long>(ntsStatus),
        static_cast<unsigned long>(ntsSubstatus));
    AppendDiagLog(std::string("ReportResult: ") + msg);

    if (_shared)
    {
        _shared->SendStatusLine(msg);
        _shared->hasPendingUnlock.store(false);
        _shared->autoLogonPending.store(false);
    }

    if (ppwszOptionalStatusText)
    {
        if (ntsStatus < 0)
            SHStrDupW(L"自动解锁未通过，请核对本机安全存储中的登录密码", ppwszOptionalStatusText);
        else
            *ppwszOptionalStatusText = nullptr;
    }
    if (pcpsiOptionalStatusIcon)
    {
        *pcpsiOptionalStatusIcon = (ntsStatus < 0) ? CPSI_ERROR : CPSI_NONE;
    }
    return S_OK;
}

IFACEMETHODIMP SesameCredential::GetUserSid(PWSTR* ppszSid)
{
    if (!ppszSid) return E_INVALIDARG;
    if (_userSid.empty())
    {
        *ppszSid = nullptr;
        return S_FALSE;
    }
    return SHStrDupW(_userSid.c_str(), ppszSid);
}

// ============================================================================
// SesameCredProvider (ICredentialProvider + ICredentialProviderSetUserArray)
// ============================================================================

SesameCredProvider::SesameCredProvider()
    : _shared(std::make_shared<CredProviderSharedState>())
{
    DllAddRef();
}

SesameCredProvider::~SesameCredProvider()
{
    UnAdvise();
    if (_pCredential)
    {
        _pCredential->Release();
        _pCredential = nullptr;
    }
    DllRelease();
}

IFACEMETHODIMP_(ULONG) SesameCredProvider::AddRef()
{
    return InterlockedIncrement(&_cRef);
}

IFACEMETHODIMP_(ULONG) SesameCredProvider::Release()
{
    LONG c = InterlockedDecrement(&_cRef);
    if (c == 0) delete this;
    return c;
}

IFACEMETHODIMP SesameCredProvider::QueryInterface(REFIID riid, void** ppv)
{
    static const QITAB qit[] =
    {
        QITABENT(SesameCredProvider, ICredentialProvider),
        QITABENT(SesameCredProvider, ICredentialProviderSetUserArray),
        { 0 }
    };
    return QISearch(this, qit, riid, ppv);
}

IFACEMETHODIMP SesameCredProvider::SetUsageScenario(CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus, DWORD dwFlags)
{
    char buf[128]{};
    std::snprintf(buf, sizeof(buf), "SetUsageScenario cpus=%d flags=0x%lX", static_cast<int>(cpus), static_cast<unsigned long>(dwFlags));
    AppendDiagLog(buf);

    // Windows 10/11 unifies many lock-screen flows under CPUS_LOGON as well as CPUS_UNLOCK_WORKSTATION.
    // Cold boot stays safe because SesameService never sends UNLOCK unless an auto-locked session is active.
    if (cpus != CPUS_UNLOCK_WORKSTATION && cpus != CPUS_LOGON)
    {
        return E_NOTIMPL;
    }
    _cpus = cpus;
    return S_OK;
}

IFACEMETHODIMP SesameCredProvider::SetSerialization(const CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION*)
{
    return E_NOTIMPL;
}

IFACEMETHODIMP SesameCredProvider::Advise(ICredentialProviderEvents* pcpe, UINT_PTR upAdviseContext)
{
    {
        std::lock_guard<std::mutex> lock(_mutex);
        if (_gitCookie != 0)
        {
            IGlobalInterfaceTable* git = nullptr;
            if (SUCCEEDED(CoCreateInstance(CLSID_StdGlobalInterfaceTable, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&git))) && git)
            {
                git->RevokeInterfaceFromGlobal(_gitCookie);
                git->Release();
            }
            _gitCookie = 0;
        }
        if (_pEvents)
        {
            _pEvents->Release();
            _pEvents = nullptr;
        }
        _pEvents = pcpe;
        if (_pEvents)
        {
            _pEvents->AddRef();
            IGlobalInterfaceTable* git = nullptr;
            if (SUCCEEDED(CoCreateInstance(CLSID_StdGlobalInterfaceTable, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&git))) && git)
            {
                if (FAILED(git->RegisterInterfaceInGlobal(_pEvents, IID_ICredentialProviderEvents, &_gitCookie)))
                {
                    _gitCookie = 0;
                }
                git->Release();
            }
        }
        _upAdviseContext = upAdviseContext;
    }
    AppendDiagLog(std::string("Advise called gitCookie=") + std::to_string(_gitCookie));
    StartPipeListener();
    return S_OK;
}

IFACEMETHODIMP SesameCredProvider::UnAdvise()
{
    StopPipeListener();
    std::lock_guard<std::mutex> lock(_mutex);
    if (_gitCookie != 0)
    {
        IGlobalInterfaceTable* git = nullptr;
        if (SUCCEEDED(CoCreateInstance(CLSID_StdGlobalInterfaceTable, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&git))) && git)
        {
            git->RevokeInterfaceFromGlobal(_gitCookie);
            git->Release();
        }
        _gitCookie = 0;
    }
    if (_pEvents)
    {
        _pEvents->Release();
        _pEvents = nullptr;
    }
    _upAdviseContext = 0;
    return S_OK;
}

IFACEMETHODIMP SesameCredProvider::SetUserArray(ICredentialProviderUserArray* users)
{
    if (!users) return E_INVALIDARG;
    DWORD count = 0;
    std::vector<UserSidEntry> collected;
    if (SUCCEEDED(users->GetCount(&count)))
    {
        for (DWORD i = 0; i < count; ++i)
        {
            ICredentialProviderUser* pUser = nullptr;
            if (SUCCEEDED(users->GetAt(i, &pUser)) && pUser)
            {
                UserSidEntry entry;
                PWSTR sid = nullptr;
                if (SUCCEEDED(pUser->GetSid(&sid)) && sid)
                {
                    entry.sid = sid;
                    CoTaskMemFree(sid);
                }
                PWSTR uname = nullptr;
                if (SUCCEEDED(pUser->GetStringValue(PKEY_Identity_UserName, &uname)) && uname)
                {
                    entry.userName = uname;
                    CoTaskMemFree(uname);
                }
                PWSTR qname = nullptr;
                if (SUCCEEDED(pUser->GetStringValue(PKEY_Identity_QualifiedUserName, &qname)) && qname)
                {
                    entry.qualifiedName = qname;
                    CoTaskMemFree(qname);
                }
                if (!entry.sid.empty())
                {
                    collected.push_back(std::move(entry));
                }
                pUser->Release();
            }
        }
    }
    {
        std::lock_guard<std::mutex> lock(_mutex);
        _users = std::move(collected);
    }
    AppendDiagLog("SetUserArray count=" + std::to_string(count));
    return S_OK;
}

SesameCredProvider::ResolvedAccount SesameCredProvider::ResolveAccountLocked(
    const std::wstring& domain,
    const std::wstring& username) const
{
    ResolvedAccount out{};
    out.domain = domain;
    out.username = username;

    const UserSidEntry* matched = nullptr;
    if (!_users.empty())
    {
        std::wstring qualified = domain.empty() ? username : (domain + L"\\" + username);
        for (const auto& u : _users)
        {
            if (!u.userName.empty() && _wcsicmp(u.userName.c_str(), username.c_str()) == 0)
            {
                matched = &u;
                break;
            }
            if (!u.qualifiedName.empty() && _wcsicmp(u.qualifiedName.c_str(), qualified.c_str()) == 0)
            {
                matched = &u;
                break;
            }
            if (!u.qualifiedName.empty())
            {
                size_t slash = u.qualifiedName.rfind(L'\\');
                if (slash != std::wstring::npos && _wcsicmp(u.qualifiedName.c_str() + slash + 1, username.c_str()) == 0)
                {
                    matched = &u;
                    break;
                }
            }
        }
        if (!matched)
        {
            matched = &_users.front();
        }
    }

    if (matched)
    {
        out.sid = matched->sid;
        if ((out.domain.empty() || out.domain == L".") && !matched->qualifiedName.empty())
        {
            size_t slash = matched->qualifiedName.find(L'\\');
            if (slash != std::wstring::npos)
            {
                out.domain = matched->qualifiedName.substr(0, slash);
                std::wstring qualUser = matched->qualifiedName.substr(slash + 1);
                if (!qualUser.empty() && _wcsicmp(qualUser.c_str(), out.username.c_str()) == 0)
                {
                    out.username = qualUser;
                }
            }
        }
    }

    // Never leave domain empty for local Windows accounts; LSA Negotiate expects machine NetBIOS name.
    if (out.domain.empty() || out.domain == L".")
    {
        out.domain = GetLocalComputerNameW();
    }

    return out;
}

IFACEMETHODIMP SesameCredProvider::GetFieldDescriptorCount(DWORD* pdwCount)
{
    if (!pdwCount) return E_INVALIDARG;
    *pdwCount = SFI_NUM_FIELDS;
    return S_OK;
}

IFACEMETHODIMP SesameCredProvider::GetFieldDescriptorAt(DWORD dwIndex, CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR** ppcpfd)
{
    if (!ppcpfd || dwIndex >= SFI_NUM_FIELDS) return E_INVALIDARG;

    auto* desc = static_cast<CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR*>(CoTaskMemAlloc(sizeof(CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR)));
    if (!desc) return E_OUTOFMEMORY;
    ZeroMemory(desc, sizeof(*desc));

    desc->dwFieldID = dwIndex;
    switch (dwIndex)
    {
    case SFI_TILEIMAGE:
        desc->cpft = CPFT_TILE_IMAGE;
        SHStrDupW(L"Image", &desc->pszLabel);
        break;
    case SFI_LABEL:
        desc->cpft = CPFT_LARGE_TEXT;
        SHStrDupW(L"芝麻开门", &desc->pszLabel);
        break;
    case SFI_STATUS:
        desc->cpft = CPFT_SMALL_TEXT;
        SHStrDupW(L"状态", &desc->pszLabel);
        break;
    }
    *ppcpfd = desc;
    return S_OK;
}

IFACEMETHODIMP SesameCredProvider::GetCredentialCount(DWORD* pdwCount, DWORD* pdwDefault, BOOL* pbAutoLogonWithDefault)
{
    if (!pdwCount || !pdwDefault || !pbAutoLogonWithDefault) return E_INVALIDARG;

    std::lock_guard<std::mutex> lock(_mutex);
    bool pending = _pCredential != nullptr && _shared->hasPendingUnlock.load();
    bool autoLogon = pending && _shared->autoLogonPending.load();

    if (pending)
    {
        // Keep tile visible & autoLogon armed across repeated Windows 10/11 GetCredentialCount calls
        // until GetSerialization() actually consumes the credential.
        *pdwCount = 1;
        *pdwDefault = 0;
        *pbAutoLogonWithDefault = autoLogon ? TRUE : FALSE;
    }
    else
    {
        *pdwCount = 0;
        *pdwDefault = CREDENTIAL_PROVIDER_NO_DEFAULT;
        *pbAutoLogonWithDefault = FALSE;
    }

    char buf[128]{};
    std::snprintf(buf, sizeof(buf), "GetCredentialCount count=%lu auto=%d", *pdwCount, *pbAutoLogonWithDefault ? 1 : 0);
    AppendDiagLog(buf);
    return S_OK;
}

IFACEMETHODIMP SesameCredProvider::GetCredentialAt(DWORD dwIndex, ICredentialProviderCredential** ppcpc)
{
    if (!ppcpc || dwIndex != 0) return E_INVALIDARG;
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_pCredential) return E_FAIL;
    return _pCredential->QueryInterface(IID_PPV_ARGS(ppcpc));
}

void SesameCredProvider::StartPipeListener()
{
    if (_pipeThread.joinable()) return;
    _stopPipe = false;
    _pipeThread = std::thread([this]() { PipeListenerLoop(); });
}

void SesameCredProvider::StopPipeListener()
{
    _stopPipe = true;
    if (_pipeThread.joinable())
    {
        if (_pipeThread.get_id() == std::this_thread::get_id())
            _pipeThread.detach();
        else
            _pipeThread.join();
    }
}

void SesameCredProvider::PipeListenerLoop()
{
    HRESULT hrCo = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    DWORD lastConnectErr = 0;

    while (!_stopPipe)
    {
        HANDLE hPipe = CreateFileW(
            kSesameCredPipeName,
            GENERIC_READ | GENERIC_WRITE,
            0,
            nullptr,
            OPEN_EXISTING,
            0,
            nullptr);

        if (hPipe == INVALID_HANDLE_VALUE)
        {
            DWORD err = GetLastError();
            if (err != lastConnectErr)
            {
                AppendDiagLog("Pipe CreateFileW failed err=" + std::to_string(err));
                lastConnectErr = err;
            }
            if (err == ERROR_PIPE_BUSY)
            {
                WaitNamedPipeW(kSesameCredPipeName, 400);
            }
            else
            {
                Sleep(300);
            }
            continue;
        }

        lastConnectErr = 0;
        _shared->SetActivePipe(hPipe);

        size_t userCount = 0;
        {
            std::lock_guard<std::mutex> lock(_mutex);
            userCount = _users.size();
        }
        char readyJson[160]{};
        std::snprintf(
            readyJson,
            sizeof(readyJson),
            "{\"evt\":\"READY\",\"cpus\":%d,\"users\":%zu}",
            static_cast<int>(_cpus),
            userCount);
        AppendDiagLog(std::string("Pipe connected: ") + readyJson);
        _shared->SendStatusLine(readyJson);

        std::string lineBuffer;
        char chunk[512];
        while (!_stopPipe)
        {
            DWORD available = 0;
            if (!PeekNamedPipe(hPipe, nullptr, 0, nullptr, &available, nullptr))
            {
                break;
            }
            if (available == 0)
            {
                Sleep(60);
                continue;
            }

            DWORD bytesRead = 0;
            if (!ReadFile(hPipe, chunk, sizeof(chunk), &bytesRead, nullptr) || bytesRead == 0)
            {
                break;
            }

            lineBuffer.append(chunk, bytesRead);
            size_t nl = lineBuffer.find('\n');
            while (nl != std::string::npos)
            {
                std::string line = lineBuffer.substr(0, nl);
                lineBuffer.erase(0, nl + 1);
                OnUnlockPayloadReceived(line);
                SecureZeroMemory(line.data(), line.size());
                nl = lineBuffer.find('\n');
            }
        }

        SecureZeroMemory(lineBuffer.data(), lineBuffer.size());
        _shared->ClearActivePipe(hPipe);
        CloseHandle(hPipe);
    }

    if (SUCCEEDED(hrCo))
    {
        CoUninitialize();
    }
}

void SesameCredProvider::OnUnlockPayloadReceived(const std::string& jsonLine)
{
    std::wstring wideJson = Utf8ToWide(jsonLine);
    if (ExtractJsonWideField(wideJson, L"cmd") != L"UNLOCK")
    {
        SecureZeroMemory(wideJson.data(), wideJson.size() * sizeof(wchar_t));
        return;
    }

    std::wstring domain = ExtractJsonWideField(wideJson, L"domain");
    std::wstring username = ExtractJsonWideField(wideJson, L"username");
    std::wstring password = ExtractJsonWideField(wideJson, L"password");
    SecureZeroMemory(wideJson.data(), wideJson.size() * sizeof(wchar_t));

    if (username.empty() || password.empty())
    {
        AppendDiagLog("OnUnlockPayloadReceived ignored: empty username or password");
        return;
    }

    ResolvedAccount resolved{};
    {
        std::lock_guard<std::mutex> lock(_mutex);
        if (_pCredential)
        {
            _pCredential->Release();
            _pCredential = nullptr;
        }
        auto* cred = new (std::nothrow) SesameCredential();
        if (!cred)
        {
            SecureZeroMemory(password.data(), password.size() * sizeof(wchar_t));
            return;
        }
        resolved = ResolveAccountLocked(domain, username);
        cred->Initialize(_cpus, _shared, resolved.sid, resolved.domain, resolved.username, password);
        _pCredential = cred;
        _shared->hasPendingUnlock.store(true);
        _shared->autoLogonPending.store(true);
    }

    SecureZeroMemory(password.data(), password.size() * sizeof(wchar_t));

    std::string domUtf8 = JsonEscape(WideToUtf8(resolved.domain));
    std::string userUtf8 = JsonEscape(WideToUtf8(resolved.username));
    char armedJson[384]{};
    std::snprintf(
        armedJson,
        sizeof(armedJson),
        "{\"evt\":\"ARMED\",\"cpus\":%d,\"domain\":\"%s\",\"user\":\"%s\",\"hasSid\":%s}",
        static_cast<int>(_cpus),
        domUtf8.c_str(),
        userUtf8.c_str(),
        resolved.sid.empty() ? "false" : "true");
    AppendDiagLog(std::string("OnUnlockPayloadReceived: ") + armedJson);
    _shared->SendStatusLine(armedJson);

    NotifyCredentialsChanged();
}

void SesameCredProvider::NotifyCredentialsChanged()
{
    DWORD cookie = 0;
    UINT_PTR adviseCtx = 0;
    ICredentialProviderEvents* fallbackEvents = nullptr;

    {
        std::lock_guard<std::mutex> lock(_mutex);
        cookie = _gitCookie;
        adviseCtx = _upAdviseContext;
        if (cookie == 0 && _pEvents)
        {
            fallbackEvents = _pEvents;
            fallbackEvents->AddRef();
        }
    }

    HRESULT hr = E_FAIL;
    if (cookie != 0)
    {
        IGlobalInterfaceTable* git = nullptr;
        if (SUCCEEDED(CoCreateInstance(CLSID_StdGlobalInterfaceTable, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&git))) && git)
        {
            ICredentialProviderEvents* marshaledEvents = nullptr;
            if (SUCCEEDED(git->GetInterfaceFromGlobal(cookie, IID_PPV_ARGS(&marshaledEvents))) && marshaledEvents)
            {
                hr = marshaledEvents->CredentialsChanged(adviseCtx);
                marshaledEvents->Release();
            }
            git->Release();
        }
    }
    else if (fallbackEvents)
    {
        hr = fallbackEvents->CredentialsChanged(adviseCtx);
        fallbackEvents->Release();
    }

    char buf[128]{};
    std::snprintf(buf, sizeof(buf), "CredentialsChanged hr=0x%08lX", static_cast<unsigned long>(hr));
    AppendDiagLog(buf);
}
