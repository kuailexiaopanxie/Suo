#pragma once

#include <windows.h>
#include <objbase.h>
#include <credentialprovider.h>
#include <ntsecapi.h>
#include <propkey.h>
#include <shlwapi.h>
#include <strsafe.h>
#include <atomic>
#include <cstdio>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <vector>

// {7A4C2B10-5E61-4F3B-9D8E-3B2E1A9F4D01}
static const GUID CLSID_SesameCredProvider =
    { 0x7A4C2B10, 0x5E61, 0x4F3B, { 0x9D, 0x8E, 0x3B, 0x2E, 0x1A, 0x9F, 0x4D, 0x01 } };

static constexpr wchar_t kSesameCredPipeName[] = L"\\\\.\\pipe\\SesameOpenGate.CredUnlockPipe.v1";

void DllAddRef();
void DllRelease();

enum SESAME_FIELD_ID
{
    SFI_TILEIMAGE = 0,
    SFI_LABEL = 1,
    SFI_STATUS = 2,
    SFI_NUM_FIELDS = 3
};

struct CredProviderSharedState
{
    std::mutex pipeWriteMutex;
    HANDLE hActivePipe = INVALID_HANDLE_VALUE;
    std::atomic<bool> hasPendingUnlock{ false };
    std::atomic<bool> autoLogonPending{ false };

    void SetActivePipe(HANDLE hPipe);
    void ClearActivePipe(HANDLE hPipe);
    void SendStatusLine(const std::string& jsonLine);
};

class SesameCredential final : public ICredentialProviderCredential2
{
public:
    SesameCredential();
    ~SesameCredential();

    HRESULT Initialize(
        CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus,
        std::shared_ptr<CredProviderSharedState> shared,
        const std::wstring& userSid,
        const std::wstring& domain,
        const std::wstring& username,
        const std::wstring& password);

    void ClearSensitiveMemory();

    // IUnknown
    IFACEMETHODIMP_(ULONG) AddRef() override;
    IFACEMETHODIMP_(ULONG) Release() override;
    IFACEMETHODIMP QueryInterface(REFIID riid, void** ppv) override;

    // ICredentialProviderCredential
    IFACEMETHODIMP Advise(ICredentialProviderCredentialEvents* pcpce) override;
    IFACEMETHODIMP UnAdvise() override;
    IFACEMETHODIMP SetSelected(BOOL* pbAutoLogon) override;
    IFACEMETHODIMP SetDeselected() override;
    IFACEMETHODIMP GetFieldState(DWORD dwFieldID, CREDENTIAL_PROVIDER_FIELD_STATE* pcpfs, CREDENTIAL_PROVIDER_FIELD_INTERACTIVE_STATE* pcpfis) override;
    IFACEMETHODIMP GetStringValue(DWORD dwFieldID, PWSTR* ppwsz) override;
    IFACEMETHODIMP GetBitmapValue(DWORD dwFieldID, HBITMAP* phbmp) override;
    IFACEMETHODIMP GetCheckboxValue(DWORD dwFieldID, BOOL* pbChecked, PWSTR* ppwszLabel) override;
    IFACEMETHODIMP GetComboBoxValueCount(DWORD dwFieldID, DWORD* pcItems, DWORD* pdwSelectedItem) override;
    IFACEMETHODIMP GetComboBoxValueAt(DWORD dwFieldID, DWORD dwItem, PWSTR* ppwszItem) override;
    IFACEMETHODIMP GetSubmitButtonValue(DWORD dwFieldID, DWORD* pdwAdjacentTo) override;
    IFACEMETHODIMP SetStringValue(DWORD dwFieldID, PCWSTR pwz) override;
    IFACEMETHODIMP SetCheckboxValue(DWORD dwFieldID, BOOL bChecked) override;
    IFACEMETHODIMP SetComboBoxSelectedValue(DWORD dwFieldID, DWORD dwSelectedItem) override;
    IFACEMETHODIMP CommandLinkClicked(DWORD dwFieldID) override;
    IFACEMETHODIMP GetSerialization(CREDENTIAL_PROVIDER_GET_SERIALIZATION_RESPONSE* pcpgsr, CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION* pcpcs, PWSTR* ppwszOptionalStatusText, CREDENTIAL_PROVIDER_STATUS_ICON* pcpsiOptionalStatusIcon) override;
    IFACEMETHODIMP ReportResult(NTSTATUS ntsStatus, NTSTATUS ntsSubstatus, PWSTR* ppwszOptionalStatusText, CREDENTIAL_PROVIDER_STATUS_ICON* pcpsiOptionalStatusIcon) override;

    // ICredentialProviderCredential2
    IFACEMETHODIMP GetUserSid(PWSTR* ppszSid) override;

private:
    LONG _cRef = 1;
    CREDENTIAL_PROVIDER_USAGE_SCENARIO _cpus = CPUS_INVALID;
    std::shared_ptr<CredProviderSharedState> _shared;
    ICredentialProviderCredentialEvents* _pCredEvents = nullptr;
    std::wstring _userSid;
    std::wstring _domain;
    std::wstring _username;
    std::wstring _password;
};

class SesameCredProvider final : public ICredentialProvider, public ICredentialProviderSetUserArray
{
public:
    SesameCredProvider();
    ~SesameCredProvider();

    // IUnknown
    IFACEMETHODIMP_(ULONG) AddRef() override;
    IFACEMETHODIMP_(ULONG) Release() override;
    IFACEMETHODIMP QueryInterface(REFIID riid, void** ppv) override;

    // ICredentialProvider
    IFACEMETHODIMP SetUsageScenario(CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus, DWORD dwFlags) override;
    IFACEMETHODIMP SetSerialization(const CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION* pcpcs) override;
    IFACEMETHODIMP Advise(ICredentialProviderEvents* pcpe, UINT_PTR upAdviseContext) override;
    IFACEMETHODIMP UnAdvise() override;
    IFACEMETHODIMP GetFieldDescriptorCount(DWORD* pdwCount) override;
    IFACEMETHODIMP GetFieldDescriptorAt(DWORD dwIndex, CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR** ppcpfd) override;
    IFACEMETHODIMP GetCredentialCount(DWORD* pdwCount, DWORD* pdwDefault, BOOL* pbAutoLogonWithDefault) override;
    IFACEMETHODIMP GetCredentialAt(DWORD dwIndex, ICredentialProviderCredential** ppcpc) override;

    // ICredentialProviderSetUserArray
    IFACEMETHODIMP SetUserArray(ICredentialProviderUserArray* users) override;

private:
    struct UserSidEntry
    {
        std::wstring sid;
        std::wstring userName;
        std::wstring qualifiedName;
    };

    struct ResolvedAccount
    {
        std::wstring sid;
        std::wstring domain;
        std::wstring username;
    };

    void StartPipeListener();
    void StopPipeListener();
    void PipeListenerLoop();
    void OnUnlockPayloadReceived(const std::string& jsonLine);
    void NotifyCredentialsChanged();
    ResolvedAccount ResolveAccountLocked(const std::wstring& domain, const std::wstring& username) const;

    LONG _cRef = 1;
    CREDENTIAL_PROVIDER_USAGE_SCENARIO _cpus = CPUS_INVALID;
    std::mutex _mutex;
    ICredentialProviderEvents* _pEvents = nullptr;
    UINT_PTR _upAdviseContext = 0;
    DWORD _gitCookie = 0;

    std::shared_ptr<CredProviderSharedState> _shared;
    std::vector<UserSidEntry> _users;
    SesameCredential* _pCredential = nullptr;

    std::atomic<bool> _stopPipe{ false };
    std::thread _pipeThread;
};
