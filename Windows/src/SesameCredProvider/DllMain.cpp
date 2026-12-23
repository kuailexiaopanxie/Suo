#include "CredProvider.h"

namespace
{
    LONG g_cDllRef = 0;

    class SesameClassFactory final : public IClassFactory
    {
    public:
        SesameClassFactory() { DllAddRef(); }
        ~SesameClassFactory() { DllRelease(); }

        IFACEMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&_cRef); }
        IFACEMETHODIMP_(ULONG) Release() override
        {
            LONG c = InterlockedDecrement(&_cRef);
            if (c == 0) delete this;
            return c;
        }

        IFACEMETHODIMP QueryInterface(REFIID riid, void** ppv) override
        {
            static const QITAB qit[] = { QITABENT(SesameClassFactory, IClassFactory), { 0 } };
            return QISearch(this, qit, riid, ppv);
        }

        IFACEMETHODIMP CreateInstance(IUnknown* pUnkOuter, REFIID riid, void** ppv) override
        {
            if (pUnkOuter) return CLASS_E_NOAGGREGATION;
            auto* provider = new (std::nothrow) SesameCredProvider();
            if (!provider) return E_OUTOFMEMORY;
            HRESULT hr = provider->QueryInterface(riid, ppv);
            provider->Release();
            return hr;
        }

        IFACEMETHODIMP LockServer(BOOL bLock) override
        {
            if (bLock) DllAddRef();
            else DllRelease();
            return S_OK;
        }

    private:
        LONG _cRef = 1;
    };
}

void DllAddRef() { InterlockedIncrement(&g_cDllRef); }
void DllRelease() { InterlockedDecrement(&g_cDllRef); }

BOOL WINAPI DllMain(HINSTANCE hinstDll, DWORD dwReason, LPVOID)
{
    if (dwReason == DLL_PROCESS_ATTACH)
    {
        DisableThreadLibraryCalls(hinstDll);
    }
    return TRUE;
}

STDAPI DllCanUnloadNow()
{
    return (g_cDllRef > 0) ? S_FALSE : S_OK;
}

STDAPI DllGetClassObject(REFCLSID rclsid, REFIID riid, void** ppv)
{
    if (!IsEqualCLSID(rclsid, CLSID_SesameCredProvider))
    {
        return CLASS_E_CLASSNOTAVAILABLE;
    }
    auto* factory = new (std::nothrow) SesameClassFactory();
    if (!factory) return E_OUTOFMEMORY;
    HRESULT hr = factory->QueryInterface(riid, ppv);
    factory->Release();
    return hr;
}
