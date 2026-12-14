<?php

/**
 * HiPay Fullservice Magento
 *
 * NOTICE OF LICENSE
 *
 * This source file is subject to the MIT License
 * that is bundled with this package in the file LICENSE.txt.
 * It is also available through the world-wide-web at this URL:
 * http://opensource.org/licenses/mit-license.php
 *
 * @copyright Copyright (c) 2016 - HiPay
 * @license   http://opensource.org/licenses/mit-license.php MIT License
 */

namespace HiPay\FullserviceMagento\Cron;

use Magento\Framework\Exception\LocalizedException;
use Magento\Framework\Phrase;
use Magento\Payment\Helper\Data;
use Magento\Sales\Api\OrderRepositoryInterface;
use Magento\Sales\Model\OrderFactory;
use Magento\Sales\Model\ResourceModel\Order\Collection as OrderCollection;
use Magento\Sales\Api\OrderManagementInterface;
use Magento\Store\Api\StoreWebsiteRelationInterface;
use Magento\Store\Model\App\Emulation;
use Magento\Store\Model\ScopeInterface;
use Magento\Store\Model\StoreManagerInterface;
use Magento\Framework\App\Config\ScopeConfigInterface;
use Magento\Framework\Stdlib\DateTime\DateTimeFactory;
use Magento\Sales\Model\Order;
use Magento\Framework\App\Area;
use HiPay\Fullservice\Enum\Transaction\TransactionState;
use HiPay\Fullservice\Enum\Transaction\TransactionStatus;
use HiPay\Fullservice\Gateway\Model\AbstractTransaction;
use HiPay\Fullservice\Gateway\Model\Transaction;
use HiPay\FullserviceMagento\Model\Gateway\Factory as ManagerFactory;
use HiPay\FullserviceMagento\Model\Gateway\Manager;
use HiPay\FullserviceMagento\Model\HipaySalesOrder;
use HiPay\FullserviceMagento\Model\HipaySalesOrderFactory;
use HiPay\FullserviceMagento\Model\OrderLockManager;
use DateTime;
use DateInterval;
use Exception;
use Psr\Log\LoggerInterface;

/**
 * HiPay module crontab
 *
 * Cancel the HiPay orders still pending after the configured delay
 *
 * @copyright Copyright (c) 2016 - HiPay
 * @license   http://www.apache.org/licenses/LICENSE-2.0 Apache 2.0 Licence
 * @link      https://github.com/hipay/hipay-fullservice-sdk-magento2
 */
class CleanPendingOrders
{
    private const CANCEL_MAX_ATTEMPTS = 24;
    private const CANCEL_RETRY_DELAY = 3600;
    private const CANCEL_CONFIRMATION_DELAY = 86400;
    private const BATCH_SIZE = 50;

    private const AUTHORIZATION_CANCELLED = 143;
    private const CARDHOLDER_CREDIT_DEBITED = 166;
    private const CARDHOLDER_CREDIT_DEBITED_168 = 168;

    private const PAID_STATUSES = [
        TransactionStatus::CAPTURE_REQUESTED,
        TransactionStatus::CAPTURED,
        TransactionStatus::PARTIALLY_CAPTURED,
        TransactionStatus::COLLECTED,
        TransactionStatus::PARTIALLY_COLLECTED,
        TransactionStatus::SETTLED,
        TransactionStatus::PARTIALLY_SETTLED,
        TransactionStatus::REFUND_REQUESTED,
        TransactionStatus::REFUNDED,
        TransactionStatus::PARTIALLY_REFUNDED,
        TransactionStatus::CHARGED_BACK,
        TransactionStatus::DEBITED,
        TransactionStatus::PARTIALLY_DEBITED,
        TransactionStatus::REFUND_REFUSED,
        self::CARDHOLDER_CREDIT_DEBITED,
        self::CARDHOLDER_CREDIT_DEBITED_168
    ];

    private const CANCELED_STATUSES = [
        TransactionStatus::CANCELLED,
        self::AUTHORIZATION_CANCELLED
    ];

    private const CANCEL_ACCEPTED_STATUSES = [
        TransactionStatus::AUTHORIZATION_CANCELLATION_REQUESTED,
        TransactionStatus::CANCELLED
    ];

    /**
     * @var Data $paymentHelper
     */
    protected $paymentHelper;

    /**
     * @var OrderFactory $_orderFactory
     */
    protected $_orderFactory;

    /**
     * @var OrderManagementInterface $_orderManagement
     */
    protected $_orderManagement;

    /**
     * @var LoggerInterface $logger
     */
    protected $logger;

    /**
     * Core store config
     *
     * @var ScopeConfigInterface
     */
    protected $_scopeConfig;

    /**
     * @var DateTimeFactory
     */
    protected $_dateTimeFactory;

    /**
     * @var StoreManagerInterface
     */
    protected $storeManager;

    /**
     * @var StoreWebsiteRelationInterface
     */
    protected $storeWebsiteRelation;

    /**
     *
     * @var ManagerFactory $_gatewayManagerFactory
     */
    protected $_gatewayManagerFactory;

    /**
     * @var Emulation
     */
    protected $_emulation;

    /**
     * @var OrderRepositoryInterface
     */
    protected $_orderRepository;

    /**
     * @var OrderLockManager
     */
    private $orderLockManager;

    /**
     * @var HipaySalesOrderFactory
     */
    private $hipaySalesOrderFactory;

    /**
     * CleanPendingOrders constructor
     *
     * @param OrderFactory                  $orderFactory
     * @param Data                          $paymentHelper
     * @param ScopeConfigInterface          $scopeConfig
     * @param LoggerInterface               $logger
     * @param OrderManagementInterface      $orderManagement
     * @param DateTimeFactory               $dateTimeFactory
     * @param StoreManagerInterface         $storeManager
     * @param StoreWebsiteRelationInterface $storeWebsiteRelation
     * @param ManagerFactory                $gatewayManagerFactory
     * @param Emulation                     $emulation
     * @param OrderRepositoryInterface      $orderRepository
     * @param OrderLockManager              $orderLockManager
     * @param HipaySalesOrderFactory        $hipaySalesOrderFactory
     */
    public function __construct(
        OrderFactory $orderFactory,
        Data $paymentHelper,
        ScopeConfigInterface $scopeConfig,
        LoggerInterface $logger,
        OrderManagementInterface $orderManagement,
        DateTimeFactory $dateTimeFactory,
        StoreManagerInterface $storeManager,
        StoreWebsiteRelationInterface $storeWebsiteRelation,
        ManagerFactory $gatewayManagerFactory,
        Emulation $emulation,
        OrderRepositoryInterface $orderRepository,
        OrderLockManager $orderLockManager,
        HipaySalesOrderFactory $hipaySalesOrderFactory
    ) {
        $this->_orderFactory = $orderFactory;
        $this->paymentHelper = $paymentHelper;
        $this->logger = $logger;
        $this->_scopeConfig = $scopeConfig;
        $this->_orderManagement = $orderManagement;
        $this->_dateTimeFactory = $dateTimeFactory;
        $this->storeManager = $storeManager;
        $this->storeWebsiteRelation = $storeWebsiteRelation;
        $this->_gatewayManagerFactory = $gatewayManagerFactory;
        $this->_emulation  = $emulation;
        $this->_orderRepository = $orderRepository;
        $this->orderLockManager = $orderLockManager;
        $this->hipaySalesOrderFactory = $hipaySalesOrderFactory;
    }

    /**
     * Cancel the pending HiPay orders older than their cancellation delay
     *
     * @return $this
     * @throws LocalizedException
     */
    public function execute()
    {
        $websites = $this->storeManager->getWebsites();

        foreach ($websites as $website) {
            $stores = $website->getStores();

            foreach ($stores as $store) {
                $storeId = $store->getId();
                $this->_emulation->startEnvironmentEmulation($storeId, Area::AREA_FRONTEND, true);
                $websiteId = $website->getId();
                $this->logger->info('Cleaning pending orders for store ' . $storeId);
                $storesId = $this->storeWebsiteRelation->getStoreByWebsiteId($websiteId);

                $paymentMethods = $this->paymentHelper->getPaymentMethods();
                $cancelPendingOrdersConfig = [];
                $pendingOrderStatusConfig = [];

                // Filter HiPay payment methods
                $hipayPaymentMethods = array_filter(array_keys($paymentMethods), function ($code) {
                    return strpos($code, 'hipay') !== false;
                });

                if (empty($hipayPaymentMethods)) {
                    $this->logger->info('No HiPay payment methods found for store ' . $storeId);
                    $this->_emulation->stopEnvironmentEmulation();
                    continue;
                }

                // Pre-fetch configuration values for HiPay payment methods
                foreach ($hipayPaymentMethods as $code) {
                    $cancelPendingOrdersConfig[$code] = $this->_scopeConfig->getValue(
                        'payment/' . $code . '/cancel_pending_order',
                        ScopeInterface::SCOPE_WEBSITE,
                        $websiteId
                    );
                    if ($cancelPendingOrdersConfig[$code]) {
                        $pendingOrderStatusConfig[$code] = $this->_scopeConfig->getValue(
                            'payment/' . $code . '/order_status',
                            ScopeInterface::SCOPE_WEBSITE,
                            $websiteId
                        );
                    }
                }

                $caseStateConditions = [];
                $methodConditions = [];

                // Build conditions for HiPay payment methods with cancel_pending_order enabled
                foreach ($hipayPaymentMethods as $code) {
                    if (empty($cancelPendingOrdersConfig[$code])) {
                        continue;
                    }

                    $caseStateConditions[] = '('
                        . $this->getConnection()->quoteInto('main_table.status = ?', $pendingOrderStatusConfig[$code])
                        . $this->getConnection()->quoteInto(' AND op.method = ?', $code)
                        . ')';
                    $methodConditions[] = $this->getMethodCondition($code, (int) $websiteId);
                }

                if (empty($methodConditions)) {
                    $this->logger->info('No orders to process for store ' . $storeId);
                    $this->_emulation->stopEnvironmentEmulation();
                    continue;
                }

                $lastOrderId = 0;
                do {
                    $collection = $this->getOrdersBatch(
                        $methodConditions,
                        $caseStateConditions,
                        $storesId,
                        $lastOrderId
                    );
                    $this->logger->info('Found ' . count($collection) . ' orders to process for store ' . $storeId);
                    foreach ($collection as $order) {
                        $lastOrderId = (int) $order->getId();
                        $this->cancelOrder($order);
                    }
                } while (count($collection) === self::BATCH_SIZE);

                $this->_emulation->stopEnvironmentEmulation();
            }
        }

        return $this;
    }

    /**
     * Cancel the order on HiPay first, the HiPay notification cancels it in Magento
     *
     * @param Order $pendingOrder
     * @return $this
     */
    protected function cancelOrder(Order $pendingOrder)
    {
        if ($this->orderLockManager->isLocked($pendingOrder)) {
            return $this;
        }

        try {
            $this->orderLockManager->lockOrder($pendingOrder);
            $order = $this->_orderRepository->get($pendingOrder->getId());
            $tracking = $this->hipaySalesOrderFactory->create()->load($order->getId(), 'order_id');

            $isUnchanged = $order->getState() === $pendingOrder->getState()
                && $order->getStatus() === $pendingOrder->getStatus();

            if ($isUnchanged && $order->canCancel() && $this->isCancelAttemptDue($tracking)) {
                $this->processCancel($order, $tracking);
            }
        } catch (\Throwable $e) {
            $this->logger->critical(
                'HiPay cron cancel failed for order ' . $pendingOrder->getIncrementId() . ': ' . $e->getMessage()
            );
        } finally {
            $this->orderLockManager->unlockOrder($pendingOrder);
        }

        return $this;
    }

    /**
     * Decide the cron action from the HiPay transaction statuses of the order
     *
     * @param Order           $order
     * @param HipaySalesOrder $tracking
     * @return void
     */
    private function processCancel(Order $order, HipaySalesOrder $tracking)
    {
        $gatewayClient = $this->getGatewayManager($order);

        try {
            $transactions = (array) $gatewayClient->requestOrderTransactionInformation($order->getIncrementId());
        } catch (Exception $e) {
            $this->saveFailedAttempt($order, $tracking, $e->getMessage());
            return;
        }

        $paidTransaction = $this->findTransactionByStatus($transactions, self::PAID_STATUSES);
        if ($paidTransaction !== null) {
            $this->stopOnPaidTransaction($order, $tracking, $paidTransaction);
            return;
        }

        $authorizedTransaction = $this->findTransactionByStatus($transactions, [TransactionStatus::AUTHORIZED]);
        if ($authorizedTransaction !== null) {
            $this->requestCancel($gatewayClient, $order, $tracking, $authorizedTransaction);
            return;
        }

        $pendingTransaction = $this->findPendingTransaction($transactions);
        if ($pendingTransaction !== null) {
            $this->saveFailedAttempt($order, $tracking, $this->formatStatus($pendingTransaction));
            return;
        }

        if ($this->findTransactionByStatus($transactions, self::CANCELED_STATUSES) !== null) {
            $this->cancelInMagento(
                $order,
                __('HiPay transaction is canceled but its notification was not received. Order canceled by cron.')
            );
            return;
        }

        $this->cancelInMagento($order);
    }

    /**
     * Request the cancel to HiPay and wait for notification 115 when HiPay accepts it
     *
     * @param Manager         $gatewayClient
     * @param Order           $order
     * @param HipaySalesOrder $tracking
     * @param Transaction     $transaction
     * @return void
     */
    private function requestCancel(
        Manager $gatewayClient,
        Order $order,
        HipaySalesOrder $tracking,
        Transaction $transaction
    ) {
        $transactionReference = $transaction->getTransactionReference();
        $order->getPayment()->setCcTransId($transactionReference);

        try {
            $operation = $gatewayClient->requestOperationCancel($transactionReference);
        } catch (Exception $e) {
            $this->saveFailedAttempt($order, $tracking, $e->getMessage());
            return;
        }

        $this->logger->info('HiPay cron cancel requested.', [
            'order_id' => $order->getIncrementId(),
            'transaction_reference' => $transactionReference,
            'status' => $operation->getStatus(),
            'message' => $operation->getMessage()
        ]);

        if (!in_array((int) $operation->getStatus(), self::CANCEL_ACCEPTED_STATUSES, true)) {
            $this->saveFailedAttempt($order, $tracking, $this->formatStatus($operation));
            return;
        }

        $tracking->setData('cancel_requested', 1)
            ->setData('cancel_attempted_at', $this->getGmtDate())
            ->save();
        $order->addCommentToStatusHistory(
            __('Cancellation requested from HiPay by cron, awaiting confirmation from HiPay.')
        )->setIsCustomerNotified(false);

        $this->_orderRepository->save($order);
    }

    /**
     * Stop the automatic cancel when HiPay already captured the payment
     *
     * @param Order           $order
     * @param HipaySalesOrder $tracking
     * @param Transaction     $transaction
     * @return void
     */
    private function stopOnPaidTransaction(Order $order, HipaySalesOrder $tracking, Transaction $transaction)
    {
        $tracking->setData('cancel_requested', 0)
            ->setData('cancel_attempts', self::CANCEL_MAX_ATTEMPTS)
            ->setData('cancel_attempted_at', $this->getGmtDate())
            ->save();

        $this->logger->critical('HiPay cron cancel stopped, the order is paid on HiPay but still pending in Magento.', [
            'order_id' => $order->getIncrementId(),
            'transaction_reference' => $transaction->getTransactionReference(),
            'status' => $transaction->getStatus()
        ]);

        $order->addCommentToStatusHistory(
            __(
                'HiPay transaction is paid (status %1) but the order is still pending. Check the order manually.',
                $transaction->getStatus()
            )
        )->setIsCustomerNotified(false);

        $this->_orderRepository->save($order);
    }

    /**
     * Return the first transaction having one of the given statuses
     *
     * @param Transaction[] $transactions
     * @param int[]         $statuses
     * @return Transaction|null
     */
    private function findTransactionByStatus(array $transactions, array $statuses)
    {
        foreach ($transactions as $transaction) {
            if (in_array((int) $transaction->getStatus(), $statuses, true)) {
                return $transaction;
            }
        }

        return null;
    }

    /**
     * Return the first transaction still in progress on HiPay
     *
     * @param Transaction[] $transactions
     * @return Transaction|null
     */
    private function findPendingTransaction(array $transactions)
    {
        foreach ($transactions as $transaction) {
            $isCanceled = in_array((int) $transaction->getStatus(), self::CANCELED_STATUSES, true);
            $state = $transaction->getState();
            $isDeclined = in_array($state, [TransactionState::DECLINED, TransactionState::ERROR], true);

            if (!$isCanceled && !$isDeclined) {
                return $transaction;
            }
        }

        return null;
    }

    /**
     * Format the HiPay status and message for logs and comments
     *
     * @param AbstractTransaction $response
     * @return string
     */
    private function formatStatus(AbstractTransaction $response)
    {
        return trim($response->getStatus() . ' ' . $response->getMessage());
    }

    /**
     * Cancel the order in Magento only, nothing can be paid on HiPay
     *
     * @param Order       $order
     * @param Phrase|null $message
     * @return void
     */
    private function cancelInMagento(Order $order, ?Phrase $message = null)
    {
        if ($message === null) {
            $websiteId = (int) $this->storeManager->getStore($order->getStoreId())->getWebsiteId();
            $message = __(
                'Order automatically canceled by cron because it has been pending for %1 minutes',
                $this->getCancellationDelay($order->getPayment()->getMethod(), $websiteId)
            );
        }

        $this->_orderManagement->cancel($order->getId());

        $orderStatus = $order->getPayment()->getMethodInstance()->getConfigData(
            'order_status_payment_canceled'
        );

        $order->setState(Order::STATE_CANCELED)->setStatus($orderStatus);
        $order->addCommentToStatusHistory(
            $message,
            $order->getStatus(),
            true
        )->setIsCustomerNotified(false);

        $this->_orderRepository->save($order);
    }

    /**
     * Keep the order pending and count the failed attempt, stop after the last one
     *
     * @param Order           $order
     * @param HipaySalesOrder $tracking
     * @param string          $error
     * @return void
     */
    private function saveFailedAttempt(Order $order, HipaySalesOrder $tracking, string $error)
    {
        $attempts = (int) $tracking->getData('cancel_attempts') + 1;
        $tracking->setData('cancel_attempts', $attempts)
            ->setData('cancel_attempted_at', $this->getGmtDate())
            ->setData('cancel_requested', 0)
            ->save();
        $error = trim($error);

        $context = [
            'order_id' => $order->getIncrementId(),
            'transaction_reference' => $order->getPayment()->getCcTransId(),
            'attempt' => $attempts,
            'error' => $error
        ];

        $comment = null;
        if ($attempts >= self::CANCEL_MAX_ATTEMPTS) {
            $this->logger->critical('HiPay cron cancel stopped, the order must be checked manually.', $context);
            $comment = __(
                'HiPay cancellation failed %1 times. Automatic cancellation stopped. Last HiPay response: %2',
                $attempts,
                $error
            );
        } else {
            $this->logger->warning('HiPay cron cancel failed, retry in one hour.', $context);
            if ($attempts === 1) {
                $comment = __(
                    'HiPay cancellation failed. Automatic retry every hour, up to %2 attempts. HiPay response: %1',
                    $error,
                    self::CANCEL_MAX_ATTEMPTS
                );
            }
        }

        if ($comment !== null) {
            $order->addCommentToStatusHistory($comment)->setIsCustomerNotified(false);
            $this->_orderRepository->save($order);
        }
    }

    /**
     * Check that the cancel is not stopped and that the retry or confirmation delay has passed
     *
     * @param HipaySalesOrder $tracking
     * @return bool
     */
    private function isCancelAttemptDue(HipaySalesOrder $tracking)
    {
        $attemptedAt = $tracking->getData('cancel_attempted_at');
        $delay = $tracking->getData('cancel_requested') ? self::CANCEL_CONFIRMATION_DELAY : self::CANCEL_RETRY_DELAY;

        return (int) $tracking->getData('cancel_attempts') < self::CANCEL_MAX_ATTEMPTS
            && ($attemptedAt === null || $attemptedAt <= $this->getGmtDate($delay));
    }

    /**
     * Load the next pending orders after the given order ID
     *
     * @param array $methodConditions
     * @param array $caseStateConditions
     * @param array $storesId
     * @param int   $lastOrderId
     * @return OrderCollection
     */
    private function getOrdersBatch(
        array $methodConditions,
        array $caseStateConditions,
        array $storesId,
        int $lastOrderId
    ) {
        $orderModel = $this->_orderFactory->create();
        /**
         * @var $collection OrderCollection
         */
        $collection = $orderModel->getCollection();
        $targetStates = [Order::STATE_NEW, Order::STATE_PENDING_PAYMENT];

        $connection = $collection->getConnection();
        $blockedOrders = $connection->select()
            ->from(['hso' => $collection->getTable('hipay_sales_order')], ['hso.entity_id'])
            ->where('hso.order_id = main_table.entity_id')
            ->where(
                $connection->quoteInto('hso.cancel_attempts >= ?', self::CANCEL_MAX_ATTEMPTS)
                . $connection->quoteInto(
                    ' OR (hso.cancel_requested = 1 AND hso.cancel_attempted_at > ?)',
                    $this->getGmtDate(self::CANCEL_CONFIRMATION_DELAY)
                )
                . $connection->quoteInto(
                    ' OR (hso.cancel_requested = 0 AND hso.cancel_attempted_at > ?)',
                    $this->getGmtDate(self::CANCEL_RETRY_DELAY)
                )
            );

        $collection->getSelect()->where(implode(' OR ', $methodConditions));
        $collection->getSelect()->where('NOT EXISTS (' . $blockedOrders . ')');
        $collection->getSelect()->where(
            new \Zend_Db_Expr(
                "(main_table.state IN ('" . implode("','", $targetStates) . "')) " .
                "OR (" . implode(' OR ', $caseStateConditions) . ")"
            )
        );

        $collection->addFieldToSelect([
            'entity_id',
            'state',
            'status',
            'store_id',
            'created_at',
            'increment_id'
        ])
            ->addFieldToFilter('main_table.store_id', ['in' => $storesId])
            ->addFieldToFilter('main_table.entity_id', ['gt' => $lastOrderId])
            ->join(
                ['op' => $orderModel->getResource()->getTable('sales_order_payment')],
                'main_table.entity_id = op.parent_id',
                ['method']
            )
            ->setOrder('main_table.entity_id', 'ASC')
            ->setPageSize(self::BATCH_SIZE);

        return $collection;
    }

    /**
     * SQL condition matching the orders of the method older than its cancellation delay
     *
     * @param string $methodCode
     * @param int    $websiteId
     * @return string
     */
    private function getMethodCondition(string $methodCode, int $websiteId)
    {
        $condition = $this->getConnection()->quoteInto('op.method = ?', $methodCode);
        $delay = $this->getCancellationDelay($methodCode, $websiteId);

        if ($delay > 0) {
            $condition .= $this->getConnection()->quoteInto(
                ' AND main_table.created_at <= ?',
                $this->getGmtDate($delay * 60)
            );
        }

        return '(' . $condition . ')';
    }

    /**
     * Connection of the sales order table
     *
     * @return \Magento\Framework\DB\Adapter\AdapterInterface
     */
    private function getConnection()
    {
        return $this->_orderFactory->create()->getResource()->getConnection();
    }

    /**
     * Current GMT date minus the given number of seconds
     *
     * @param int $seconds
     * @return string
     */
    private function getGmtDate(int $seconds = 0)
    {
        return (new DateTime($this->_dateTimeFactory->create()->gmtDate('Y-m-d H:i:s')))
            ->sub(new DateInterval('PT' . $seconds . 'S'))
            ->format('Y-m-d H:i:s');
    }

    /**
     * Gateway manager of the order, with the MOTO credentials when the order was placed in MOTO
     *
     * @param  \Magento\Sales\Model\Order $order
     * @return \HiPay\FullserviceMagento\Model\Gateway\Manager
     */
    protected function getGatewayManager($order)
    {
        return $this->_gatewayManagerFactory->create(
            $order,
            ['forceMoto' => (bool) $order->getPayment()->getAdditionalInformation('is_moto')]
        );
    }

    /**
     * Retrieve the configured cancellation delay.
     *
     * @param string $methodCode
     * @param int    $websiteId
     * @return int
     */
    protected function getCancellationDelay(string $methodCode, int $websiteId)
    {
        $configPath = "payment/{$methodCode}/cancellation_deadline";

        return (int) $this->_scopeConfig->getValue(
            $configPath,
            ScopeInterface::SCOPE_WEBSITE,
            $websiteId
        );
    }
}
