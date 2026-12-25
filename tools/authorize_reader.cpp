/*
  authorize_reader: authorizes a connected e-reader for the Adobe ID of this Mac.

  Adobe Digital Editions does this when you connect a new e-reader. This tool
  does the same with libgourou. It follows the "Authorize eReader over USB"
  code of the ACSM Input plugin for Calibre by Leseratte10 (GPL-3.0), which the
  plugin author tested with a PocketBook:
  https://github.com/Leseratte10/acsm-calibre-plugin

  The tool works only for e-readers that show the folder
  .adobe-digital-editions with a device.xml file on their USB volume.

  SECURITY: this tool sends a signed request to the Adobe activation server
  and writes the Adobe credentials of the user (the private license key
  included) to the e-reader. An e-reader needs these to open the books.
  It uses one of the e-reader registrations of the Adobe ID.

  The e-reader gets only the Adobe keys of the account, also if the account has
  ByteBooks keys. A Kobo does not know the ByteBooks keys, and it refuses books
  when its file has both sets:
  https://github.com/Leseratte10/acsm-calibre-plugin/issues/202

  Usage: authorize_reader -D <adept dir> -r <reader .adobe-digital-editions dir> [-n]
    -n  Dry run: build and sign the request, send nothing, write nothing.

  This file is part of Shelve (MIT License). It links to libgourou (LGPL-3.0).
*/

#include <getopt.h>
#include <sys/stat.h>

#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include <pugixml.hpp>

// The headers below are included first, so that the next #define changes
// only the DRMProcessor class.
#include <bytearray.h>
#include <device.h>
#include <drmprocessorclient.h>
#include <fulfillment_item.h>
#include <libgourou_common.h>
#include <user.h>

// libgourou keeps the functions that sign a request private. This tool needs
// signNode() and addNonce() for a request that libgourou does not build.
#define private public
#include <libgourou.h>
#undef private

#include "drmprocessorclientimpl.h"

static const char* ADEPT_NS = "http://ns.adobe.com/adept";
// The typo "Digitial" is in Adobe Digital Editions too. The server expects it.
static const char* PRODUCT_NAME = "ADOBE Digitial Editions";

// The address that Adobe Digital Editions 4.5 writes to an e-reader.
static const char* ADOBE_SERVER = "http://adeactivate.adobe.com/adept";

static bool fileExists(const std::string& path, bool nonEmpty = false)
{
    struct stat st;
    if (stat(path.c_str(), &st) != 0) return false;
    return !nonEmpty || st.st_size > 0;
}

// The name of a node without its namespace prefix.
static std::string localName(const pugi::xml_node& node)
{
    std::string name = node.name();
    size_t colon = name.find(':');
    return colon == std::string::npos ? name : name.substr(colon + 1);
}

static std::string trim(const std::string& s)
{
    size_t a = s.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return "";
    size_t b = s.find_last_not_of(" \t\r\n");
    return s.substr(a, b - a + 1);
}

// E-readers do not all use the same namespace prefix in device.xml, so this
// reads the file by local name.
struct ReaderDevice
{
    std::string deviceClass, deviceType, fingerprint, hobbes;

    bool load(const std::string& path)
    {
        pugi::xml_document doc;
        if (!doc.load_file(path.c_str())) return false;
        for (pugi::xml_node node : doc.document_element().children())
        {
            std::string name = localName(node);
            std::string text = trim(node.child_value());
            if (name == "deviceClass") deviceClass = text;
            else if (name == "deviceType") deviceType = text;
            else if (name == "fingerprint") fingerprint = text;
            else if (name == "version" && std::string(node.attribute("name").value()) == "hobbes")
                hobbes = node.attribute("value").value();
        }
        return !deviceClass.empty() && !deviceType.empty() && !fingerprint.empty();
    }
};

static void append(pugi::xml_node& parent, const char* name, const std::string& value)
{
    parent.append_child(name).append_child(pugi::node_pcdata).set_value(value.c_str());
}

static std::string xmlEscape(const std::string& s)
{
    std::string out;
    for (char c : s)
    {
        switch (c)
        {
        case '&': out += "&amp;"; break;
        case '<': out += "&lt;"; break;
        case '>': out += "&gt;"; break;
        case '"': out += "&quot;"; break;
        default: out += c;
        }
    }
    return out;
}

int main(int argc, char** argv)
{
    std::string adeptDir, readerDir;
    bool dryRun = false;

    int c;
    while ((c = getopt(argc, argv, "D:r:n")) != -1)
    {
        switch (c)
        {
        case 'D': adeptDir = optarg; break;
        case 'r': readerDir = optarg; break;
        case 'n': dryRun = true; break;
        default: adeptDir.clear();
        }
    }
    if (adeptDir.empty() || readerDir.empty())
    {
        std::cerr << "Usage: authorize_reader -D <adept dir> -r <reader .adobe-digital-editions dir> [-n]" << std::endl;
        return 2;
    }

    std::string readerDeviceFile = readerDir + "/device.xml";
    std::string readerActivationFile = readerDir + "/activation.xml";

    // Never replace an authorization that is already on the e-reader.
    if (fileExists(readerActivationFile, true))
    {
        std::cerr << "Error : E_SHELVE_READER_ALREADY_AUTHORIZED" << std::endl;
        return 1;
    }

    ReaderDevice reader;
    if (!reader.load(readerDeviceFile))
    {
        std::cerr << "Error : E_SHELVE_READER_DEVICE_FILE" << std::endl;
        return 1;
    }

    try
    {
        DRMProcessorClientImpl client;
        gourou::DRMProcessor processor(&client, adeptDir + "/device.xml", adeptDir + "/activation.xml",
                                       adeptDir + "/devicesalt");
        gourou::User* user = processor.getUser();
        gourou::Device& device = *processor.getDevice();

        bool byteBooksAccount = processor.usesByteBooks();
        processor.useByteBooks(false);
        if (processor.usesByteBooks())
        {
            std::cerr << "Error : E_SHELVE_READER_NO_ADOBE_KEYS" << std::endl;
            return 1;
        }
        auto address = [&](const char* property) {
            return byteBooksAccount ? ADOBE_SERVER : xmlEscape(user->getProperty(property));
        };

        // --- The request: this Mac asks, as a proxy, to activate the e-reader.
        pugi::xml_document request;
        pugi::xml_node decl = request.append_child(pugi::node_declaration);
        decl.append_attribute("version") = "1.0";

        pugi::xml_node root = request.append_child("adept:activate");
        root.append_attribute("xmlns:adept") = ADEPT_NS;
        root.append_attribute("requestType") = "initial";

        append(root, "adept:fingerprint", reader.fingerprint);
        append(root, "adept:deviceType", reader.deviceType);
        append(root, "adept:clientOS", device["clientOS"]);
        append(root, "adept:clientLocale", device["clientLocale"]);
        append(root, "adept:clientVersion", device["deviceClass"]);

        pugi::xml_node proxy = root.append_child("adept:proxyDevice");
        append(proxy, "adept:softwareVersion", device["hobbes"]);
        append(proxy, "adept:clientOS", device["clientOS"]);
        append(proxy, "adept:clientLocale", device["clientLocale"]);
        append(proxy, "adept:clientVersion", device["deviceClass"]);
        append(proxy, "adept:deviceType", device["deviceType"]);
        append(proxy, "adept:productName", PRODUCT_NAME);
        append(proxy, "adept:fingerprint", device["fingerprint"]);
        pugi::xml_node token = proxy.append_child("adept:activationToken");
        append(token, "adept:user", user->getUUID());
        append(token, "adept:device", user->getDeviceUUID());

        pugi::xml_node target = root.append_child("adept:targetDevice");
        if (!reader.hobbes.empty()) append(target, "adept:softwareVersion", reader.hobbes);
        append(target, "adept:clientVersion", reader.deviceClass);
        append(target, "adept:deviceType", reader.deviceType);
        append(target, "adept:productName", PRODUCT_NAME);
        append(target, "adept:fingerprint", reader.fingerprint);

        processor.addNonce(root);
        append(root, "adept:user", user->getUUID());
        processor.signNode(root);

        if (dryRun)
        {
            // Show the structure only. The values include identifiers and a signature.
            std::cout << "Dry run. Request elements:" << std::endl;
            for (pugi::xml_node node : root.children())
                std::cout << "  " << node.name() << std::endl;
            return 0;
        }

        std::string url = user->getProperty("//adept:activationURL") + "/Activate";
        gourou::ByteArray reply = processor.sendRequest(request, url);

        pugi::xml_document replyDoc;
        if (!replyDoc.load_buffer(reply.data(), reply.length()) ||
            localName(replyDoc.document_element()) != "activationToken")
        {
            std::cerr << "Error : E_SHELVE_UNEXPECTED_REPLY" << std::endl;
            return 1;
        }

        // --- The activation file for the e-reader. Adobe sends the token with
        // a namespace declaration, and Adobe Digital Editions stores it without.
        pugi::xml_node replyRoot = replyDoc.document_element();
        replyRoot.remove_attribute("xmlns");
        std::ostringstream tokenXML;
        replyRoot.print(tokenXML, "", pugi::format_raw);

        std::ostringstream out;
        out << "<?xml version=\"1.0\"?>"
            << "<activationInfo xmlns=\"" << ADEPT_NS << "\">"
            << "<adept:activationServiceInfo xmlns:adept=\"" << ADEPT_NS << "\">"
            << "<adept:authURL>" << address("//adept:authURL") << "</adept:authURL>"
            << "<adept:userInfoURL>" << address("//adept:userInfoURL") << "</adept:userInfoURL>"
            << "<adept:activationURL>" << address("//adept:activationURL") << "</adept:activationURL>"
            << "<adept:certificate>" << user->getProperty("//adept:activationServiceInfo/adept:certificate", false) << "</adept:certificate>"
            << "</adept:activationServiceInfo>"
            << "<adept:credentials xmlns:adept=\"" << ADEPT_NS << "\">"
            << "<adept:user>" << user->getUUID() << "</adept:user>"
            << "<adept:licenseCertificate>" << user->getProperty("//adept:credentials/adept:licenseCertificate", false) << "</adept:licenseCertificate>"
            << "<adept:privateLicenseKey>" << user->getPrivateLicenseKey() << "</adept:privateLicenseKey>"
            << "<adept:authenticationCertificate>" << user->getProperty("//adept:credentials/adept:authenticationCertificate", false) << "</adept:authenticationCertificate>";
        if (user->getLoginMethod() != "anonymous" && !user->getUsername().empty())
            out << "<adept:username method=\"" << xmlEscape(user->getLoginMethod()) << "\">"
                << xmlEscape(user->getUsername()) << "</adept:username>";
        out << "</adept:credentials>" << tokenXML.str() << "</activationInfo>";

        std::ofstream file(readerActivationFile, std::ios::binary | std::ios::trunc);
        file << out.str();
        file.close();
        if (!file)
        {
            std::cerr << "Error : E_SHELVE_READER_WRITE" << std::endl;
            return 1;
        }

        std::cout << "E-reader authorized" << std::endl;
        return 0;
    }
    catch (std::exception& e)
    {
        std::cerr << "Error : " << e.what() << std::endl;
        return 1;
    }
}
