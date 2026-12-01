import { runtimeCatalog } from '../../../core/runtime-catalog';
import { Component, OnInit, OnDestroy, inject, signal } from '@angular/core';
import { DatePipe, NgFor, NgIf } from '@angular/common';
import { FormsModule } from '@angular/forms';
import { forkJoin, Subscription } from 'rxjs';
import { MasterDataService } from '../../../core/services/master-data.service';
import { UserService } from '../../../core/services/user.service';
import {
  Client,
  ClientImportResult,
  ClientApiCall,
  ClientOrigin,
  DocumentLookup,
  Vehicle,
  MasterKind,
  MasterForm,
  MasterRecord,
} from '../../../shared/models/master-data.model';
import { State } from '../../../shared/models/user.model';
import { AuthService } from '../../../core/services/auth.service';
import { firstError, rucError, validateForm } from '../../../shared/validation';
import {
  normalizeClientName,
  phoneCountries,
  splitClientPhone,
} from '../../../shared/client-inputs';

@Component({
  selector: 'app-master-data',
  standalone: true,
  imports: [DatePipe, NgFor, NgIf, FormsModule],
  templateUrl: './master-data.component.html',
  styleUrl: './master-data.component.scss',
})
export class MasterDataComponent implements OnInit, OnDestroy {
  readonly catalog = runtimeCatalog;
  readonly alertStates = runtimeCatalog.states.filter(state => state.type === 'alert');
  private readonly service = inject(MasterDataService);
  private readonly users = inject(UserService);
  readonly auth = inject(AuthService);
  readonly tabs: { kind: MasterKind; label: string }[] = [
    { kind: 'clients', label: 'Clientes' },
    { kind: 'vehicles', label: 'Vehículos' },
    { kind: 'gps-devices', label: 'Dispositivos GPS' },
    { kind: 'event-types', label: 'Tipos de evento' },
  ];
  kind: MasterKind = 'clients';
  records = signal<MasterRecord[]>([]);
  states = signal<State[]>([]);
  clients = signal<Client[]>([]);
  vehicles = signal<Vehicle[]>([]);
  loading = signal(true);
  showModal = signal(false);
  saving = signal(false);
  importing = signal(false);
  origin: ClientOrigin | '' = '';
  checkingDocument = signal(false);
  documentLookup = signal<DocumentLookup | null>(null);
  documentMessage = signal('');
  importResult = signal<ClientImportResult | null>(null);
  apiHistoryVisible = signal(false);
  apiCalls = signal<ClientApiCall[]>([]);
  apiHistoryError = signal('');
  apiHistoryLoading = signal(false);
  private historyRequest?: Subscription;
  private importRequest?: Subscription;
  private documentRequest?: Subscription;
  editing = signal<MasterRecord | null>(null);
  error = signal('');
  success = signal('');
  form: MasterForm = {};
  readonly phoneCountries = phoneCountries();
  fieldErrors = signal<Record<string, string>>({});
  private listRequestId = 0;
  private referenceRequestId = 0;
  private profileSubscription?: Subscription;

  ngOnInit(): void {
    this.profileSubscription = this.auth.profileChanges.subscribe(() => {
      this.resetImport();
      this.resetDocumentLookup();
      this.showModal.set(false);
      this.editing.set(null);
      this.listRequestId++;
      this.referenceRequestId++;
      this.clients.set([]);
      this.vehicles.set([]);
      this.records.set([]);
      this.load();
      if (this.auth.isAdmin()) this.loadReferences();
    });
    // Perfiles y estados administrativos solo son necesarios para el CRUD.
    if (this.auth.isAdmin()) {
      this.users.getProfiles().subscribe({
        next: ({ states }) => this.states.set(states),
        error: (err) =>
          this.error.set(err?.error?.error || 'No se pudieron cargar los estados administrativos'),
      });
      this.loadReferences();
    }
    this.load();
  }

  select(kind: MasterKind): void {
    if (this.kind === kind) return;
    this.resetImport();
    this.resetDocumentLookup();
    this.showModal.set(false);
    this.kind = kind;
    this.load();
  }

  load(): void {
    const kind = this.kind;
    const requestId = ++this.listRequestId;
    this.loading.set(true);
    this.error.set('');
    const filters = kind === 'clients' ? { origin: this.origin || undefined } : {};
    this.service.list<MasterRecord>(kind, filters).subscribe({
      next: (data) => {
        if (requestId !== this.listRequestId || kind !== this.kind) return;
        this.records.set(data[kind.replace('-', '_')] || []);
        this.loading.set(false);
      },
      error: (err) => {
        if (requestId !== this.listRequestId || kind !== this.kind) return;
        this.error.set(err?.error?.error || 'No se pudieron cargar los datos');
        this.loading.set(false);
      },
    });
  }

  loadReferences(): void {
    if (!this.auth.isAdmin()) return;
    const requestId = ++this.referenceRequestId;
    forkJoin({
      clients: this.service.clients(false),
      vehicles: this.service.vehicles(undefined, false),
    }).subscribe({
      next: (data) => {
        if (requestId !== this.referenceRequestId) return;
        this.clients.set(data.clients['clients'] || []);
        this.vehicles.set(data.vehicles['vehicles'] || []);
      },
      error: (err) => {
        if (requestId !== this.referenceRequestId) return;
        this.error.set(
          err?.error?.error || 'No se pudieron cargar las relaciones de datos maestros',
        );
      },
    });
  }

  blank(): MasterForm {
    const state_id = this.states().find((state) => state.is_active === true)?.id;
    return this.kind === 'clients'
      ? {
          document_type: 'RUC',
          document_number: '',
          business_name: '',
          contact_name: '',
          phone_country: 'PE',
          phone: '',
          email: '',
          address: '',
          state_id,
        }
      : this.kind === 'vehicles'
        ? {
            client_id: null,
            plate: '',
            brand: '',
            model: '',
            color: '',
            vehicle_type: '',
            state_id,
          }
        : this.kind === 'gps-devices'
          ? {
              vehicle_id: null,
              imei: '',
              serial_number: '',
              model: '',
              provider: '',
              sim_number: '',
              state_id,
            }
          : {
              code: '',
              name: '',
              description: '',
              default_priority: runtimeCatalog.parameters['default_priority'],
              generates_alert: true,
              expected_action: '',
              state_id,
            };
  }

  open(record: MasterRecord | null = null): void {
    if (!this.auth.isAdmin()) return;
    this.resetDocumentLookup();
    this.editing.set(record);
    this.form = record ? { ...record } : { ...this.blank() };
    if (this.kind === 'clients' && record)
      Object.assign(this.form, splitClientPhone(record.phone, record.phone_country));
    this.error.set('');
    this.fieldErrors.set({});
    this.showModal.set(true);
  }
  close(): void {
    if (this.saving()) return;
    this.resetDocumentLookup();
    this.showModal.set(false);
  }
  ngOnDestroy(): void {
    this.resetImport();
    this.resetDocumentLookup();
    this.profileSubscription?.unsubscribe();
    this.listRequestId++;
    this.referenceRequestId++;
  }
  private resetImport(): void {
    this.importRequest?.unsubscribe();
    this.importing.set(false);
    this.importResult.set(null);
    this.historyRequest?.unsubscribe();
    this.apiHistoryVisible.set(false);
    this.apiCalls.set([]);
    this.apiHistoryError.set('');
    this.apiHistoryLoading.set(false);
  }

  loadApiHistory(): void {
    if (!this.auth.isAdmin() || this.kind !== 'clients') return;
    this.historyRequest?.unsubscribe();
    this.apiHistoryVisible.set(true);
    this.apiHistoryLoading.set(true);
    this.apiHistoryError.set('');
    this.historyRequest = this.service.clientApiHistory().subscribe({
      next: ({ calls }) => {
        this.apiCalls.set(calls);
        this.apiHistoryLoading.set(false);
      },
      error: err => {
        this.apiHistoryError.set(err?.error?.error || 'No se pudo cargar la actividad de API.');
        this.apiHistoryLoading.set(false);
      },
    });
  }

  resetDocumentLookup(): void {
    this.documentRequest?.unsubscribe();
    this.checkingDocument.set(false);
    this.documentLookup.set(null);
    this.documentMessage.set('');
  }

  consultDocument(): void {
    const kind = this.form.document_type;
    if (!this.auth.isAdmin() || this.checkingDocument() || (kind !== 'RUC' && kind !== 'DNI')) return;
    this.resetDocumentLookup();
    const number = (this.form.document_number || '').trim();
    const error = kind === 'RUC' ? rucError(number)
      : /^[0-9]{8}$/.test(number) ? '' : 'El DNI debe contener exactamente 8 dígitos';
    if (error) {
      this.documentMessage.set(error);
      return;
    }
    this.checkingDocument.set(true);
    this.documentRequest = this.service.lookupDocument(kind, number).subscribe({
      next: result => {
        this.checkingDocument.set(false);
        this.documentLookup.set(result);
        this.form.document_number = number;
        this.form.business_name = result.business_name;
        if (result.address) this.form.address = result.address;
      },
      error: err => {
        this.checkingDocument.set(false);
        this.documentMessage.set(err?.error?.error || 'No se pudo consultar el documento.');
      },
    });
  }

  importCoolbox(): void {
    if (this.kind !== 'clients' || !this.auth.isAdmin() || this.importing()) return;
    this.importing.set(true);
    this.importResult.set(null);
    this.error.set('');
    this.importRequest = this.service.importCoolbox().subscribe({
      next: result => {
        this.importing.set(false);
        this.importResult.set(result);
        this.load();
        this.loadReferences();
      },
      error: err => {
        this.importing.set(false);
        this.error.set(err?.error?.error || 'No se pudo completar la importación de COOLBOX.');
      },
    });
  }
  registerGps(vehicle: MasterRecord): void {
    if (!this.auth.isAdmin()) return;
    if (!vehicle.plate || !vehicle.client_id) {
      this.error.set('No se pudo identificar el vehículo');
      return;
    }
    const linkedVehicle: Vehicle = {
      ...vehicle,
      plate: vehicle.plate,
      client_id: vehicle.client_id,
    };
    // Puede haberse registrado en otro navegador después de cargar referencias.
    if (!this.vehicles().some((item) => item.id === vehicle.id))
      this.vehicles.update((items) => [...items, linkedVehicle]);
    this.select('gps-devices');
    this.open();
    this.form.vehicle_id = vehicle.id;
  }
  gpsLabel(vehicle: MasterRecord): string {
    const devices = vehicle.gps_devices || [];
    return devices.length
      ? devices
          .map(
            (device) =>
              `${device.serial_number || device.imei} (${device.state?.name || 'Sin estado'})`,
          )
          .join(', ')
      : 'Sin GPS registrado';
  }
  normalizeName(field: 'business_name' | 'contact_name'): void {
    if (typeof this.form[field] === 'string')
      this.form[field] = normalizeClientName(this.form[field]);
  }
  isInternalDocument(): boolean {
    return (
      this.editing()?.document_type === 'Código interno' &&
      this.form.document_type === 'Código interno'
    );
  }
  save(): void {
    if (!this.auth.isAdmin() || this.saving() || this.checkingDocument()) return;
    this.fieldErrors.set(
      validateForm(this.kind, this.form, !!this.editing(), this.editing() || undefined),
    );
    const error = firstError(this.fieldErrors());
    if (error) {
      this.error.set(error);
      return;
    }
    if (this.kind === 'clients') {
      this.normalizeName('business_name');
      this.normalizeName('contact_name');
      if (this.form.document_type === 'CE') {
        this.form.document_number = this.form.document_number?.trim().toUpperCase();
      }
    }
    const data = { ...this.form };
    delete data.verification;
    delete data.origin;
    if (this.documentLookup()) data.document_proof = this.documentLookup()?.proof;
    Reflect.deleteProperty(data, 'verification_json');
    this.saving.set(true);
    const item = this.editing();
    const request = item
      ? this.service.update(this.kind, item.id, data)
      : this.service.create(this.kind, data);
    request.subscribe({
      next: (response) => {
        this.saving.set(false);
        this.success.set(response.message);
        this.showModal.set(false);
        this.loadReferences();
        this.load();
        setTimeout(() => this.success.set(''), 3000);
      },
      error: (err) => {
        this.saving.set(false);
        this.error.set(err?.error?.error || 'No se pudo guardar');
      },
    });
  }
  remove(record: MasterRecord): void {
    if (
      !this.auth.isAdmin() ||
      !confirm('¿Eliminar este registro? Si tiene relaciones, deberá cambiarlo a Inactivo.')
    )
      return;
    this.service.delete(this.kind, record.id).subscribe({
      next: (response) => {
        this.success.set(response.message);
        this.loadReferences();
        this.load();
      },
      error: (err) => this.error.set(err?.error?.error || 'No se pudo eliminar'),
    });
  }
  title(record: MasterRecord): string {
    return (
      (this.kind === 'gps-devices'
        ? record.serial_number || record.imei
        : record.business_name || record.plate || record.name) || ''
    );
  }
  detail(record: MasterRecord): string {
    if (this.kind === 'gps-devices')
      return [record.model, record.imei ? `IMEI ${record.imei}` : ''].filter(Boolean).join(' · ');
    return this.kind === 'event-types'
      ? record.description || record.name || ''
      : record.document_number ||
          [record.brand, record.model].filter(Boolean).join(' ') ||
          record.serial_number ||
          record.code ||
          '';
  }
}
