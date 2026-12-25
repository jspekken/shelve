// Runs the bundled tools against a stand-in for the ByteBooks, Adobe and library
// servers. It needs no network and no account.
//
// ByteBooks took over the Adobe servers in 2026. A new registration has two sets
// of keys. New library servers accept only the ByteBooks set, old ones only the
// Adobe set. These tests check which set signs each request.

#include <dirent.h>
#include <getopt.h>
#include <libgen.h>
#include <locale>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <functional>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include <openssl/pkcs12.h>
#include <openssl/rsa.h>
#include <openssl/x509.h>
#include <pugixml.hpp>

#include <bytearray.h>
#include <device.h>
#include <drmprocessorclient.h>
#include <fulfillment_item.h>
#include <libgourou_common.h>
#include <user.h>
#define private public
#include <libgourou.h>
#undef private

#include "drmprocessorclientimpl.h"
#include "loan_export.h"
#include "utils_common.h"

static int failures = 0;
#define CHECK(condition) \
    do { if (!(condition)) { failures++; std::cerr << "FAILED line " << __LINE__ << ": " #condition << std::endl; } } while (0)

static const std::string NEW_SERVER = "https://activate.dtsbytebooks.com/adept";
static const std::string OLD_SERVER = "http://adeactivate.adobe.com/adept";
static const std::string LIBRARY = "http://library.test/fulfillment";
static const std::string USER = "urn:uuid:11111111-2222-3333-4444-555555555555";
static const std::string NS = " xmlns=\"http://ns.adobe.com/adept\"";

// MARK: Keys

static std::string base64(const unsigned char* data, int length)
{
    return gourou::ByteArray(data, length).toBase64();
}

struct Key
{
    EVP_PKEY* pkey = EVP_RSA_gen(1024);

    X509* x509()
    {
        X509* cert = X509_new();
        X509_gmtime_adj(X509_getm_notBefore(cert), 0);
        X509_gmtime_adj(X509_getm_notAfter(cert), 86400);
        X509_set_pubkey(cert, pkey);
        X509_sign(cert, pkey, EVP_sha256());
        return cert;
    }

    std::string certificate()
    {
        unsigned char* der = nullptr;
        int length = i2d_X509(x509(), &der);
        return base64(der, length);
    }

    std::string pkcs12(const std::string& password)
    {
        PKCS12* p12 = PKCS12_create(password.c_str(), "", pkey, x509(), nullptr, 0, 0, 0, 0, 0);
        unsigned char* der = nullptr;
        int length = i2d_PKCS12(p12, &der);
        return base64(der, length);
    }

    /// The data that this key signed. Empty if another key signed it.
    std::string recover(const std::string& signature)
    {
        gourou::ByteArray in = gourou::ByteArray::fromBase64(signature);
        unsigned char out[256];
        size_t length = sizeof(out);
        EVP_PKEY_CTX* ctx = EVP_PKEY_CTX_new(pkey, nullptr);
        EVP_PKEY_verify_recover_init(ctx);
        EVP_PKEY_CTX_set_rsa_padding(ctx, RSA_PKCS1_PADDING);
        int ok = EVP_PKEY_verify_recover(ctx, out, &length, in.data(), in.length());
        EVP_PKEY_CTX_free(ctx);
        return ok == 1 ? std::string((char*)out, length) : "";
    }

    std::string decrypt(const std::string& text)
    {
        gourou::ByteArray in = gourou::ByteArray::fromBase64(text);
        unsigned char out[256];
        size_t length = sizeof(out);
        EVP_PKEY_CTX* ctx = EVP_PKEY_CTX_new(pkey, nullptr);
        EVP_PKEY_decrypt_init(ctx);
        EVP_PKEY_CTX_set_rsa_padding(ctx, RSA_PKCS1_PADDING);
        // OpenSSL returns random data for another key, so check the length of the fields too.
        int ok = EVP_PKEY_decrypt(ctx, out, &length, in.data(), in.length());
        EVP_PKEY_CTX_free(ctx);
        if (ok != 1 || length < 18) return "";
        size_t name = out[16];
        if (17 + name >= length || 18 + name + out[17 + name] != length) return "";
        return std::string((char*)out, length);
    }
};

// MARK: The servers

struct Request
{
    std::string url, signer;
    pugi::xml_document body;
    bool flagged() const { return url.find("ofByteBooks=1") != std::string::npos; }
    bool is(const std::string& path) const { return url.substr(0, url.find('?')) == path; }
};

struct Servers
{
    Key authNew, authOld, userNew, userOld;
    bool libraryIsOld = false;
    bool passwordReset = false;
    bool adobeKeys = true;
    std::string signInName, signInPassword;
    std::vector<Request*> requests;

    std::string reply(const std::string& url, const std::string& post)
    {
        auto request = new Request;
        request->url = url;
        requests.push_back(request);
        if (!post.empty())
        {
            request->body.load_string(post.c_str());
            std::string signature = request->body.select_node("/*/adept:signature").node().text().get();
            if (!signature.empty())
                request->signer = !userNew.recover(signature).empty() ? "ByteBooks" : !userOld.recover(signature).empty() ? "Adobe" : "nobody";
        }
        bool flag = request->flagged();
        std::string path = url.substr(0, url.find('?'));

        // As activate.dtsbytebooks.com answered in December 2026.
        auto both = [&](Key& bb, Key& adobe) {
            return (flag ? "<certificate ofByteBooks=\"true\">" + bb.certificate() + "</certificate>" : "")
                + "<certificate>" + adobe.certificate() + "</certificate>";
        };
        std::string home = flag ? NEW_SERVER : OLD_SERVER;
        std::string name = path.substr(path.rfind('/') + 1);

        if (name == "ActivationServiceInfo")
            return "<activationServiceInfo" + NS + "><authURL>" + home + "</authURL><userInfoURL>" + home + "</userInfoURL>"
                + both(authNew, authOld) + "</activationServiceInfo>";
        if (name == "AuthenticationServiceInfo")
            return "<authenticationServiceInfo" + NS + "><authURL>" + home + "</authURL>" + both(authNew, authOld)
                + "</authenticationServiceInfo>";
        if (name == "SignInDirect") return signIn(request->body, flag);
        if (name == "Activate")
            return "<activationToken" + NS + "><device>urn:uuid:99999999-2222-3333-4444-555555555555</device><fingerprint>"
                + std::string(request->body.select_node("//adept:targetDevice/adept:fingerprint").node().text().get())
                + "</fingerprint><deviceType>standalone</deviceType><activationURL>" + home + "</activationURL><user>" + USER
                + "</user><signature>server</signature></activationToken>";
        if (name == "InitLicenseService") return "<success" + NS + "/>";

        // A library server accepts one set only, and an old one does not know the flag.
        std::string wanted = libraryIsOld ? "Adobe" : "ByteBooks";
        std::string refusal = "<error" + NS + " data=\"E_ADEPT_INVALID_CERTIFICATE " + url + "\"/>";
        if (name == "Auth")
        {
            std::string license = request->body.select_node("//adept:licenseCertificate").node().text().get();
            return license == "license-" + wanted && flag != libraryIsOld ? "<success" + NS + "/>" : refusal;
        }
        if (name == "LicenseServiceInfo")
            return "<licenseServiceInfo" + NS + "><licenseURL>http://license.test</licenseURL><certificate>service</certificate></licenseServiceInfo>";
        if (name == "Fulfill") return request->signer == wanted && flag != libraryIsOld ? fulfillment() : refusal;
        if (name == "LoanReturn") return request->signer == wanted && flag != libraryIsOld ? "<envelope" + NS + "/>" : refusal;
        if (name == "Notify") return "<success" + NS + "/>";
        if (name == "book.epub") return std::string("PK\5\6", 4) + std::string(18, '\0'); // An empty zip file.
        throw std::runtime_error("The test server does not know " + url);
    }

    std::string signIn(pugi::xml_document& body, bool flag)
    {
        if (passwordReset) return "<error" + NS + " data=\"E_ADEPT_RESET_PW_REQUIRED " + NEW_SERVER + "/SignInDirect\"/>";
        std::string data = (flag ? authNew : authOld).decrypt(body.select_node("//adept:signInData").node().text().get());
        if (data.empty()) return "<error" + NS + " data=\"E_AUTH_FAILED\"/>";
        signInName = data.substr(17, (unsigned char)data[16]);
        signInPassword = data.substr(18 + signInName.size());
        std::string password = base64((const unsigned char*)data.data(), 16);
        std::string reply = "<credentials" + NS + "><user>" + USER + "</user><username method=\"AdobeID\">" + signInName + "</username>";
        if (flag)
            reply += "<pkcs12 ofByteBooks=\"true\">" + userNew.pkcs12(password) + "</pkcs12>"
                "<licenseCertificate ofByteBooks=\"true\">license-ByteBooks</licenseCertificate>";
        if (adobeKeys)
            reply += "<pkcs12>" + userOld.pkcs12(password) + "</pkcs12><licenseCertificate>license-Adobe</licenseCertificate>";
        return reply + "<encryptedPrivateLicenseKey>" + body.select_node("//adept:encryptedPrivateLicenseKey").node().text().get()
            + "</encryptedPrivateLicenseKey></credentials>";
    }

    static std::string fulfillment()
    {
        return "<envelope" + NS + "><fulfillmentResult><fulfillment>loan-1</fulfillment><returnable>true</returnable>"
            "<resourceItemInfo><resource>urn:uuid:book</resource><src>" + LIBRARY + "/book.epub</src>"
            "<metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><dc:title>Book</dc:title><dc:format>application/epub+zip</dc:format></metadata>"
            "<licenseToken><user>" + USER + "</user><licenseURL>http://license.test</licenseURL><permissions><display><loan>loan-1</loan>"
            "<until>2099-01-01T00:00:00Z</until></display></permissions></licenseToken></resourceItemInfo></fulfillmentResult>"
            "<loanToken><user>" + USER + "</user><operatorURL>" + LIBRARY + "</operatorURL><loan>loan-1</loan>"
            "<signature>server</signature></loanToken>"
            "<notify><notifyURL>" + LIBRARY + "/Notify</notifyURL><body><user>" + USER + "</user></body></notify></envelope>";
    }

    std::vector<Request*> to(const std::string& path)
    {
        std::vector<Request*> found;
        for (auto request : requests) if (request->is(path)) found.push_back(request);
        return found;
    }

    /// One word for each request to a path: the signer, and "+" if the request has the ByteBooks flag.
    std::string trace(const std::string& path)
    {
        std::string out;
        for (auto request : to(path))
            out += (out.empty() ? "" : " ") + request->signer + (request->flagged() ? "+" : "");
        return out;
    }
};

static Servers* servers;

class TestClient : public DRMProcessorClientImpl
{
public:
    std::string sendHTTPRequest(const std::string& url, const std::string& post, const std::string&,
                                std::map<std::string, std::string>*, int fd, bool) override
    {
        std::string reply = servers->reply(url, post);
        if (fd && write(fd, reply.data(), reply.size()) < 0) throw std::runtime_error("write");
        return fd ? "" : reply;
    }
};

// MARK: The tools, with the test client

#define DRMProcessorClientImpl TestClient
#define main tool
namespace activate {
#include "adept_activate.cpp"
}
namespace download {
#include "acsmdownloader.cpp"
}
namespace loans {
#include "adept_loan_mgt.cpp"
}
namespace reader {
#include "authorize_reader.cpp"
}
#undef main
#undef DRMProcessorClientImpl

struct Result { int status; std::string output; };

static Result run(int (*tool)(int, char**), std::vector<std::string> arguments)
{
    // Each tool runs one time in the app, so its variables keep old values here.
    download::deviceFile = loans::deviceFile = "device.xml";
    download::activationFile = loans::activationFile = "activation.xml";
    download::devicekeyFile = loans::devicekeyFile = "devicesalt";
    arguments.insert(arguments.begin(), "tool");
    std::vector<char*> argv;
    for (auto& argument : arguments) argv.push_back(&argument[0]);
    argv.push_back(nullptr);
    optind = 1;
    optreset = 1;
    std::ostringstream text;
    auto out = std::cout.rdbuf(text.rdbuf());
    auto err = std::cerr.rdbuf(text.rdbuf());
    int status = tool((int)arguments.size(), argv.data());
    std::cout.rdbuf(out);
    std::cerr.rdbuf(err);
    return { status, text.str() };
}

// MARK: Files

static std::string root;

static std::string read(const std::string& path)
{
    std::ifstream file(path, std::ios::binary);
    std::stringstream text;
    text << file.rdbuf();
    return text.str();
}

static void save(const std::string& path, const std::string& text)
{
    std::ofstream(path, std::ios::binary) << text;
}

static int count(const std::string& text, const std::string& part)
{
    int n = 0;
    for (size_t at = text.find(part); at != std::string::npos; at = text.find(part, at + 1)) n++;
    return n;
}

/// A Mac with its own servers. Each test starts with a new one.
struct Mac
{
    std::string adept, output, ticket;

    Mac()
    {
        static int number = 0;
        std::string home = root + "/" + std::to_string(++number);
        mkdir(home.c_str(), 0700);
        adept = home + "/adept";
        output = home + "/out";
        mkdir(output.c_str(), 0700);
        ticket = home + "/book.acsm";
        save(ticket, "<fulfillmentToken" + NS + "><distributor>urn:uuid:shop</distributor><operatorURL>" + LIBRARY
             + "</operatorURL><transaction>1</transaction><expiration>2099-01-01T00:00:00+00:00</expiration>"
             "<resourceItemInfo><resource>urn:uuid:book</resource></resourceItemInfo><hmac>hmac</hmac></fulfillmentToken>");
        servers = new Servers;
    }

    std::string activation() { return read(adept + "/activation.xml"); }
    Result signIn() { return run(activate::tool, { "-u", "reader@example.com", "-p", "secret", "-O", adept }); }
    Result get() { return run(download::tool, { "-D", adept, "-O", output, ticket }); }

    std::string loanFile()
    {
        DIR* dir = opendir((adept + "/loans").c_str());
        std::string found;
        while (dirent* entry = dir ? readdir(dir) : nullptr)
            if (strstr(entry->d_name, ".xml")) found = entry->d_name;
        if (dir) closedir(dir);
        return found;
    }

    Result giveBack()
    {
        std::string file = loanFile();
        return run(loans::tool, { "-D", adept, "-r", file.substr(0, file.find('.')) });
    }

    void knowLibrary()
    {
        std::string text = activation();
        size_t end = text.rfind("</activationInfo>");
        text.insert(end, "<adept:operatorURLList xmlns:adept=\"http://ns.adobe.com/adept\"><adept:operatorURL>" + LIBRARY
                    + "/Fulfill</adept:operatorURL></adept:operatorURLList>");
        save(adept + "/activation.xml", text);
    }

    /// The registration as Shelve 0.4.0 and Adobe Digital Editions 4.5 made it: one
    /// set of keys, without the ofByteBooks attribute, and the old address.
    void makeOld()
    {
        CHECK(signIn().status == 0);
        pugi::xml_document doc;
        doc.load_file((adept + "/activation.xml").c_str());
        for (auto found : doc.select_nodes("//*[@ofByteBooks='true']")) found.node().parent().remove_child(found.node());
        for (auto found : doc.select_nodes("//*[@ofByteBooks]")) found.node().remove_attribute("ofByteBooks");
        for (auto found : doc.select_nodes("//*[contains(text(), 'dtsbytebooks')]"))
            found.node().text().set("https://adeactivate.adobe.com/adept");
        doc.save_file((adept + "/activation.xml").c_str());
        servers->requests.clear();
    }
};

// MARK: Tests

static void testSignInKeepsBothSetsOfKeys()
{
    Mac mac;
    Result result = mac.signIn();
    CHECK(result.status == 0);
    CHECK(servers->signInName == "reader@example.com");
    CHECK(servers->signInPassword == "secret");
    CHECK(!servers->requests.empty());
    for (auto request : servers->requests)
    {
        CHECK(request->url.find(NEW_SERVER) == 0);
        CHECK(request->flagged());
    }
    CHECK(servers->trace(NEW_SERVER + "/Activate") == "ByteBooks+");

    pugi::xml_document doc;
    CHECK(doc.load_string(mac.activation().c_str()));
    for (std::string name : { "pkcs12", "licenseCertificate", "authenticationCertificate" })
    {
        std::string path = "/activationInfo/adept:credentials/adept:" + name;
        CHECK(doc.select_nodes(path.c_str()).size() == 2);
        CHECK(doc.select_nodes((path + "[@ofByteBooks='true']").c_str()).size() == 1);
    }
    CHECK(doc.select_nodes("/activationInfo/adept:credentials/adept:user").size() == 1);
    CHECK(doc.select_nodes("/activationInfo/adept:credentials/adept:privateLicenseKey").size() == 1);
    CHECK(doc.select_node("/activationInfo/adept:activationServiceInfo/adept:activationURL").node().text().get() == NEW_SERVER);
}

static void testSignInTellsAboutAPasswordReset()
{
    Mac mac;
    servers->passwordReset = true;
    Result result = mac.signIn();
    CHECK(result.status != 0);
    CHECK(result.output.find("E_ADEPT_RESET_PW_REQUIRED") != std::string::npos);
}

static void testNewLibraryGetsTheByteBooksKey()
{
    Mac mac;
    CHECK(mac.signIn().status == 0);
    CHECK(mac.get().status == 0);
    CHECK(servers->trace(LIBRARY + "/Auth") == "+");
    CHECK(servers->trace(NEW_SERVER + "/InitLicenseService") == "ByteBooks+");
    CHECK(servers->trace(LIBRARY + "/Fulfill") == "ByteBooks+");
    CHECK(servers->trace(LIBRARY + "/LicenseServiceInfo") == "+");
    CHECK(servers->trace(LIBRARY + "/Notify") == "ByteBooks+");
    CHECK(!read(mac.output + "/Book.epub").empty());
}

static void testOldLibraryGetsTheAdobeKey()
{
    Mac mac;
    CHECK(mac.signIn().status == 0);
    servers->libraryIsOld = true;
    CHECK(mac.get().status == 0);
    CHECK(servers->trace(LIBRARY + "/Auth") == "+ ");
    CHECK(servers->trace(NEW_SERVER + "/InitLicenseService") == "Adobe");
    CHECK(servers->trace(LIBRARY + "/Fulfill") == "Adobe");
    CHECK(servers->trace(LIBRARY + "/Notify") == "Adobe");
}

// The tool skips /Auth for a library in this list, so it does not know which key the library accepts.
static void testKnownOldLibraryGetsTheAdobeKeyAfterARefusal()
{
    Mac mac;
    CHECK(mac.signIn().status == 0);
    mac.knowLibrary();
    servers->libraryIsOld = true;
    CHECK(mac.get().status == 0);
    CHECK(servers->to(LIBRARY + "/Auth").empty());
    CHECK(servers->trace(LIBRARY + "/Fulfill") == "ByteBooks+ Adobe");
}

static void testRetriedRequestHasOneSignature()
{
    Mac mac;
    CHECK(mac.signIn().status == 0);
    mac.knowLibrary();
    servers->libraryIsOld = true;
    CHECK(mac.get().status == 0);
    CHECK(servers->to(LIBRARY + "/Fulfill").size() == 2);
    for (auto request : servers->to(LIBRARY + "/Fulfill"))
    {
        CHECK(request->body.select_nodes("/adept:fulfill/adept:signature").size() == 1);
        CHECK(request->body.select_nodes("//hmac").size() == 1);
    }
}

static void testOldRegistrationWorksAsBefore()
{
    Mac mac;
    mac.makeOld();
    servers->libraryIsOld = true;
    CHECK(mac.get().status == 0);
    CHECK(servers->trace(LIBRARY + "/Auth") == "");
    CHECK(servers->to(LIBRARY + "/Auth").size() == 1);
    CHECK(servers->trace("https://adeactivate.adobe.com/adept/InitLicenseService") == "Adobe");
    CHECK(servers->trace(LIBRARY + "/Fulfill") == "Adobe");
    for (auto request : servers->requests) CHECK(!request->flagged());
    CHECK(mac.giveBack().output.find("successfully returned") != std::string::npos);
}

static void testOldRegistrationShowsTheRefusalOfANewLibrary()
{
    Mac mac;
    mac.makeOld();
    Result result = mac.get();
    CHECK(result.status != 0);
    CHECK(result.output.find("E_ADEPT_INVALID_CERTIFICATE") != std::string::npos);
}

static void testLoanReturnUsesTheKeyOfTheLoan()
{
    for (bool old : { false, true })
    {
        Mac mac;
        CHECK(mac.signIn().status == 0);
        servers->libraryIsOld = old;
        CHECK(mac.get().status == 0);
        CHECK(mac.giveBack().output.find("successfully returned") != std::string::npos);
        CHECK(servers->trace(LIBRARY + "/LoanReturn") == (old ? "Adobe" : "ByteBooks+"));
    }
}

static void testLoanFromBeforeTheNewSignInCanBeReturned()
{
    Mac mac;
    mac.makeOld();
    servers->libraryIsOld = true;
    CHECK(mac.get().status == 0);
    std::string name = mac.loanFile(), loan = read(mac.adept + "/loans/" + name);
    CHECK(loan.find("yteBooks") == std::string::npos);

    // Shelve keeps the loan records when the user registers again.
    mac.adept += "-new";
    CHECK(mac.signIn().status == 0);
    mkdir((mac.adept + "/loans").c_str(), 0700);
    save(mac.adept + "/loans/" + name, loan);
    CHECK(mac.giveBack().output.find("successfully returned") != std::string::npos);
    CHECK(servers->trace(LIBRARY + "/LoanReturn") == "Adobe");
}

// A Kobo does not know the ByteBooks keys. With both sets in its file it refused
// books, and with the file of Adobe Digital Editions 4.5 it opened them:
// https://github.com/Leseratte10/acsm-calibre-plugin/issues/202
static void testReaderGetsOnlyTheAdobeKeys()
{
    for (bool old : { false, true })
    {
        Mac mac;
        if (old) mac.makeOld(); else CHECK(mac.signIn().status == 0);
        std::string device = mac.output + "/reader";
        mkdir(device.c_str(), 0700);
        save(device + "/device.xml", "<deviceInfo" + NS + "><deviceClass>Kobo</deviceClass><deviceType>mobile</deviceType>"
             "<fingerprint>reader-fingerprint</fingerprint></deviceInfo>");
        servers->requests.clear();
        Result result = run(reader::tool, { "-D", mac.adept, "-r", device });
        CHECK(result.status == 0);

        std::string server = old ? "https://adeactivate.adobe.com/adept" : NEW_SERVER;
        CHECK(servers->trace(server + "/Activate") == "Adobe");
        std::string file = read(device + "/activation.xml");
        pugi::xml_document doc;
        CHECK(doc.load_string(file.c_str()));
        CHECK(count(file, "yteBooks") == 0);
        CHECK(count(file, "dtsbytebooks") == 0);
        CHECK(std::string(doc.select_node("//adept:licenseCertificate").node().text().get()) == "license-Adobe");
        for (std::string name : { "certificate", "licenseCertificate", "authenticationCertificate", "privateLicenseKey" })
            CHECK(doc.select_nodes(("//adept:" + name).c_str()).size() == 1);
        pugi::xml_document mine;
        mine.load_string(mac.activation().c_str());
        std::string adobe = "[not(@ofByteBooks='true')]";
        for (std::string name : { "adept:activationServiceInfo/adept:certificate", "adept:credentials/adept:authenticationCertificate" })
        {
            std::string expected = mine.select_node(("//" + name + adobe).c_str()).node().text().get();
            CHECK(!expected.empty());
            CHECK(expected == doc.select_node(("//" + name).c_str()).node().text().get());
        }

        // An e-reader that has an authorization keeps it.
        servers->requests.clear();
        CHECK(run(reader::tool, { "-D", mac.adept, "-r", device }).status != 0);
        CHECK(servers->requests.empty());
        CHECK(read(device + "/activation.xml") == file);
    }
}

static void testReaderStaysWithoutAFileIfThereAreNoAdobeKeys()
{
    Mac mac;
    servers->adobeKeys = false;
    CHECK(mac.signIn().status == 0);
    save(mac.output + "/device.xml", "<deviceInfo" + NS + "><deviceClass>Kobo</deviceClass><deviceType>mobile</deviceType>"
         "<fingerprint>reader-fingerprint</fingerprint></deviceInfo>");
    servers->requests.clear();
    Result result = run(reader::tool, { "-D", mac.adept, "-r", mac.output });
    CHECK(result.status != 0);
    CHECK(result.output.find("E_SHELVE_READER_NO_ADOBE_KEYS") != std::string::npos);
    CHECK(servers->requests.empty());
    CHECK(read(mac.output + "/activation.xml").empty());
}

int main()
{
    char folder[] = "/tmp/shelve-test-XXXXXX";
    root = mkdtemp(folder);
    gourou::DRMProcessor::setLogLevel(gourou::LG_LOG_ERROR);

    testSignInKeepsBothSetsOfKeys();
    testSignInTellsAboutAPasswordReset();
    testNewLibraryGetsTheByteBooksKey();
    testOldLibraryGetsTheAdobeKey();
    testKnownOldLibraryGetsTheAdobeKeyAfterARefusal();
    testRetriedRequestHasOneSignature();
    testOldRegistrationWorksAsBefore();
    testOldRegistrationShowsTheRefusalOfANewLibrary();
    testLoanReturnUsesTheKeyOfTheLoan();
    testLoanFromBeforeTheNewSignInCanBeReturned();
    testReaderGetsOnlyTheAdobeKeys();
    testReaderStaysWithoutAFileIfThereAreNoAdobeKeys();

    if (root.find("/tmp/shelve-test-") == 0) std::system(("rm -rf '" + root + "'").c_str());
    if (failures) std::cerr << failures << " checks failed" << std::endl;
    return failures ? 1 : 0;
}
