#include "CredProvider.h"
#include <vector>

namespace
{
    std::wstring Utf8ToWide(const std::string& utf8)
    {
        if (utf8.empty()) return L"";
        int len = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()), nullptr, 0);
        if (len <= 0) return L"";
        std::wstring out(static_cast<size_t>(len), L'\0');
        MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()), out.data(), len);
        return out;
    }

    // Zero-dependency UTF-16 JSON field extractor supporting standard escapes + \uXXXX (for special password chars)
    int HexDigitValue(wchar_t ch)
    {
        if (ch >= L'0' && ch <= L'9') return ch - L'0';
        if (ch >= L'a' && ch <= L'f') return 10 + (ch - L'a');
        if (ch >= L'A' && ch <= L'F') return 10 + (ch - L'A');
        return -1;
    }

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

    // Packs a flat contiguous KERB_INTERACTIVE_UNLOCK_LOGON buffer with relative pointer offsets as required by LogonUI.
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

        // Domain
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
    const std::wstring& userSid,
    const std::wstring& domain,
    const std::wstring& username,
    const std::wstring& password)
{
    _cpus = cpus;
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
    if (pbAutoLogon) *pbAutoLogon = !_password.empty();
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
        return S_OK;
    }

    ULONG authPkg = 0;
    HRESULT hr = LookupNegotiatePackage(&authPkg);
    if (FAILED(hr)) return hr;

    BYTE* serialized = nullptr;
    DWORD cbSerialized = 0;
    hr = PackInteractiveUnlockLogon(_cpus, _domain, _username, _password, &serialized, &cbSerialized);

    // Wipe password from credential memory immediately after serialization
    ClearSensitiveMemory();

    if (FAILED(hr)) return hr;

    pcpcs->ulAuthenticationPackage = authPkg;
    pcpcs->clsidCredentialProvider = CLSID_SesameCredProvider;
    pcpcs->rgbSerialization = serialized;
    pcpcs->cbSerialization = cbSerialized;
    *pcpgsr = CPGSR_RETURN_CREDENTIAL_FINISHED;
    return S_OK;
}

IFACEMETHODIMP SesameCredential::ReportResult(
    NTSTATUS ntsStatus,
    NTSTATUS,
    PWSTR* ppwszOptionalStatusText,
    CREDENTIAL_PROVIDER_STATUS_ICON* pcpsiOptionalStatusIcon)
{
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
{
    DllAddRef();
}

SesameCredProvider::~SesameCredProvider()
{
    StopPipeListener();
    if (_pCredential)
    {
        _pCredential->Release();
        _pCredential = nullptr;
    }
    if (_pEvents)
    {
        _pEvents->Release();
        _pEvents = nullptr;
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

IFACEMETHODIMP SesameCredProvider::SetUsageScenario(CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus, DWORD)
{
    // Strictly activate only on Unlock Workstation (never cold boot/BitLocker/UAC)
    if (cpus != CPUS_UNLOCK_WORKSTATION)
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
        if (_pEvents) _pEvents->Release();
        _pEvents = pcpe;
        if (_pEvents) _pEvents->AddRef();
        _upAdviseContext = upAdviseContext;
    }
    StartPipeListener();
    return S_OK;
}

IFACEMETHODIMP SesameCredProvider::UnAdvise()
{
    StopPipeListener();
    std::lock_guard<std::mutex> lock(_mutex);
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
    std::lock_guard<std::mutex> lock(_mutex);
    _users = std::move(collected);
    return S_OK;
}

std::wstring SesameCredProvider::ResolveUserSidLocked(const std::wstring& domain, const std::wstring& username) const
{
    if (_users.empty()) return L"";
    std::wstring qualified = domain.empty() ? username : (domain + L"\\" + username);
    for (const auto& u : _users)
    {
        if (!u.userName.empty() && _wcsicmp(u.userName.c_str(), username.c_str()) == 0)
            return u.sid;
        if (!u.qualifiedName.empty() && _wcsicmp(u.qualifiedName.c_str(), qualified.c_str()) == 0)
            return u.sid;
        if (!u.qualifiedName.empty())
        {
            size_t slash = u.qualifiedName.rfind(L'\\');
            if (slash != std::wstring::npos && _wcsicmp(u.qualifiedName.c_str() + slash + 1, username.c_str()) == 0)
                return u.sid;
        }
    }
    return _users.front().sid;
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
    if (_pCredential && _autoLogonPending)
    {
        *pdwCount = 1;
        *pdwDefault = 0;
        *pbAutoLogonWithDefault = TRUE;
        _autoLogonPending = false;
    }
    else
    {
        // Keep lock screen clean and unobtrusive until SesameService verifies proximity
        *pdwCount = 0;
        *pdwDefault = CREDENTIAL_PROVIDER_NO_DEFAULT;
        *pbAutoLogonWithDefault = FALSE;
    }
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
        _pipeThread.join();
    }
}

void SesameCredProvider::PipeListenerLoop()
{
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
            Sleep(400);
            continue;
        }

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
                Sleep(80);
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
        CloseHandle(hPipe);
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

    if (username.empty() || password.empty()) return;

    ICredentialProviderEvents* eventsToNotify = nullptr;
    UINT_PTR adviseCtx = 0;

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
        std::wstring sid = ResolveUserSidLocked(domain, username);
        cred->Initialize(_cpus, sid, domain, username, password);
        _pCredential = cred;
        _autoLogonPending = true;

        if (_pEvents)
        {
            eventsToNotify = _pEvents;
            eventsToNotify->AddRef();
            adviseCtx = _upAdviseContext;
        }
    }

    SecureZeroMemory(password.data(), password.size() * sizeof(wchar_t));

    if (eventsToNotify)
    {
        eventsToNotify->CredentialsChanged(adviseCtx);
        eventsToNotify->Release();
    }
}
